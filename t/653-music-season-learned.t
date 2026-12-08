# tests-for: lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm perl/Music/08_music_routes.pl public/js/music.js templates/apps/video/markup.html.ep perl/help/topics_apps.pl
# covers:    The season-level learned flag and the two-click re-learn. The
#            folder's cache row marks the season learned even when the current
#            episode has no window; a forced re-learn ignores that cache and the
#            current window and queues a job; a running job answers scanning;
#            the player paints Season Learned and arms on the first press, and
#            only a second press inside the window forces the scan again.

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

# --- source: the three labels, the client and the route ---------------------
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/id="<%= \$miss %>_learn_intro"/, 'the Learn button exists');
like($markup, qr/data-learn-label="<%= &subs::ui\('Learn this season'\) %>"/,
	'the learn label is a fixed, translated control');
like($markup, qr/data-learned-label="<%= &subs::ui\('Season Learned'\) %>"/,
	'the learned label is a fixed, translated control');
like($markup, qr/data-armed-label="<%= &subs::ui\('Click again to relearn'\) %>"/,
	'the armed label is a fixed, translated control');
like($markup, qr/&subs::ui\('Learn this season'\) %><\/button>/,
	'the visible default is still Learn this season');

my $js = read_file("$root/public/js/music.js");
like($js, qr/var musicIntroLearned = \{\}/, 'the season map exists');
like($js, qr/var musicIntroSeasonChecked = \{\}/, 'one status read per entry is remembered');
like($js, qr/function musicIntroSeasonPaint/, 'the button has a season paint');
like($js, qr/function musicIntroSeasonCheck/, 'the client asks for the season flag');
like($js, qr/function musicIntroArm\(entry\)/, 'the first press arms a re-learn');
like($js, qr/musicIntroArmed\.key === key/, 'the second press is detected on the armed entry');
like($js, qr/musicIntroDetect\(entry, true, true\)/, 'the second press forces the scan');
like($js, qr/!!musicIntroFor\(entry\) \|\| !!musicCreditsFor\(entry\) \|\| !!\(folder && musicIntroLearned\[folder\]\)/,
	'a known file window also marks the season learned');
like($js, qr/function musicIntroDetect\(entry, manual, force\)/, 'detect accepts a force');
like($js, qr/!force && \(musicIntroFor\(entry\) \|\| musicCreditsFor\(entry\)\)/, 'a forced ask skips the current-window early return');
like($js, qr/force: manual \? 1 : 0/, 'the manual press posts force');
like($js, qr/action: 'status'/, 'the season flag is read from the read-only status');
like($js, qr/T\('Learning…'\)/, 'a scan says Learning');
like($js, qr/Click again to relearn/, 'the armed label is used');
like($js, qr/Season Learned/, 'the learned label is used');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/music_intro_detect_status\(\$folder, \$file, \$force, \$credits_only, \$chapters\)/,
	'detect reads the season-scan status');
like($routes, qr/music_intro_scan_status\(\$folder, \$file, \$credits_only\)/,
	'status reads the season-scan status');
like($routes, qr/season_learned => \(\$status->\{'season_learned'\}/,
	'the route carries season_learned in both replies');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_intro_season_learned/, 'the season helper is in the domain loader map');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/'Season Learned'/, 'the help names Season Learned');
like($help, qr/'Click again to relearn'/, 'and the armed label');
like($help, qr/Click again to relearn for a few seconds/,
	'and explains that the first press only prepares');
like($help, qr/replacing the windows already stored/,
	'and that a forced re-learn replaces the stored windows');

# --- the server flags against a stubbed cache and queue ---------------------
{
	package T653Minion;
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
	*subs::minion_grabber = sub { return bless {}, 'T653Minion' };
	*subs::job_runner_pid = sub { return 0 };
	# The real enqueue starts the detached runner; this test drives the Minion
	# fallback, so it says the platform had no runner to start.
	*subs::music_intro_runner_start = sub { return 0 };
}

my $dir = tempdir(CLEANUP => 1);
my $file = "$dir/ep1.mp4";
my $other = "$dir/ep2.mp4";
my $window = { start => 10, end => 50, source => 'audio' };

# No cache: the season is not learned and this file has no window.
%CACHE = ();
$T653Minion::ENQUEUES = 0;
my $status = subs::music_intro_scan_status($dir, $file);
is($status->{'state'}, 'idle', 'no job row is idle');
is($status->{'season_learned'}, 0, 'no folder cache is not learned');
is($status->{'file_cached'}, 0, 'and this file has no window');

# The folder was scanned, but only another episode got a window.
%CACHE = ('intro' => { $other => $window });
$T653Minion::ENQUEUES = 0;
$status = subs::music_intro_scan_status($dir, $file);
is($status->{'season_learned'}, 1, 'the folder cache marks the season learned');
is($status->{'file_cached'}, 0, 'but this episode has no window');
is($status->{'cached'}, 0, 'cached stays the current-file flag');

$status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'season_learned'}, 1, 'detect also reports the season learned');
is($status->{'cached'}, 0, 'without a window for this file');
like($status->{'reason'} // '', qr/already been scanned/,
	'and says the season was already scanned');
is($T653Minion::ENQUEUES, 0, 'so nothing is queued without force');

# A forced ask ignores the folder cache and queues the re-scan.
$status = subs::music_intro_detect_status($dir, $file, 1);
is($status->{'season_learned'}, 1, 'a forced ask still says the season is learned');
is($status->{'queued'}, 1, 'a forced ask queues the re-scan');
is($status->{'scanning'}, 0, 'and is not merely scanning');
is($T653Minion::ENQUEUES, 1, 'exactly one job is queued');

# A window for this file: cached without force, ignored under force.
%CACHE = ('intro' => { $file => $window });
$T653Minion::ENQUEUES = 0;
$status = subs::music_intro_detect_status($dir, $file, 0);
is($status->{'cached'}, 1, 'a window for this file answers cached without force');
is($status->{'season_learned'}, 1, 'and the season is learned');
is($T653Minion::ENQUEUES, 0, 'and nothing is queued');

$status = subs::music_intro_detect_status($dir, $file, 1);
is($status->{'cached'}, 0, 'a forced ask ignores the window already there');
is($status->{'queued'}, 1, 'and queues the re-learn');
is($status->{'season_learned'}, 1, 'the season stays learned while it runs');
is($T653Minion::ENQUEUES, 1, 'exactly one job');

# A fresh job row answers scanning, even under force, without queueing.
%CACHE = (
	'intro' => { $other => $window },
	'intro_job' => { at => time, start => time - 5, phase => 'match', done => 1, total => 3, label => 'ep2.mp4' },
);
$T653Minion::ENQUEUES = 0;
$status = subs::music_intro_detect_status($dir, $file, 1);
is($status->{'scanning'}, 1, 'a running job answers scanning even under force');
is($status->{'phase'}, 'match', 'with the progress phase');
is($status->{'season_learned'}, 1, 'and the season flag');
is($T653Minion::ENQUEUES, 0, 'and queues nothing');

$status = subs::music_intro_scan_status($dir, $file);
is($status->{'state'}, 'scanning', 'the read-only status sees the same run');
is($status->{'season_learned'}, 1, 'with the season flag');
is($status->{'phase'}, 'match', 'and the phase');

# The enqueue floor: the cache blocks without force, but not with it.
%CACHE = ('intro' => { $other => $window }, 'intro_job' => { at => time - 120 });
$T653Minion::ENQUEUES = 0;
is(subs::music_intro_detect_enqueue($dir, 0), 0,
	'without force the existing cache blocks a second run');
is($T653Minion::ENQUEUES, 0, 'and no job is queued');
is(subs::music_intro_detect_enqueue($dir, 1), 1,
	'a forced run ignores the cache and a marker past the minute floor');
is($T653Minion::ENQUEUES, 1, 'and queues exactly one job');

done_testing();
