# tests-for: scripts/intro_detect_runner.pl lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl
# covers:    The season scan runs outside the tree. A runner row carries its pid;
#            a live pid is scanning, a dead one is not, and a "starting" row with
#            no pid yet is given a moment. The runner takes one lock per folder
#            and calls the shared detector body, and the domain loader names the
#            helpers. The double fork hands the scan to a grandchild and the
#            launcher exits, so the caller returns instead of waiting for it.
#            The playing file rides along as the priority read, so the first
#            playback can skip before the season's full pass finishes.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Intro.pm";

# --- the liveness answer ------------------------------------------------------
is(subs::music_intro_runner_alive({ runner => 1, pid => $$, at => time }), 1,
	'a runner with this process pid is alive');
is(subs::music_intro_runner_alive({ runner => 1, pid => 99_999_999, at => time }), 0,
	'a runner whose pid is gone is not alive');
is(subs::music_intro_runner_alive({ runner => 1, pid => 0, phase => 'starting', at => time }), 1,
	'a starting row is given a moment to exec');
is(subs::music_intro_runner_alive({ runner => 1, pid => 0, at => time - 60 }), 0,
	'a starting row that never got a pid is dead');
is(subs::music_intro_runner_alive({ at => time }), 1,
	'a Minion fallback row keeps the old fresh/stalled rules');

is(subs::_music_intro_fork_action(0), 'run', 'the grandchild runs the runner');
is(subs::_music_intro_fork_action(12345), 'exit', 'the intermediate child exits');
is(subs::_music_intro_fork_action(undef), 'fail', 'a failed fork is fatal');

# --- the source contract ------------------------------------------------------
my $intro = read_file("$root/lib/JawnOS/Domain/Intro.pm");
like($intro, qr/sub music_intro_detector_run/, 'the detector body is shared');
like($intro, qr/sub music_intro_priority_detect/, 'a quick pass reads the playing file first');
like($intro, qr/sub music_intro_episode_files/, 'the quick pass lists the season folder itself');
like($intro, qr/--priority/, 'the runner start passes the playing file');
like($intro, qr/priority => \$priority/, 'the Minion fallback carries the playing file');
like($intro, qr/sub music_intro_runner_start/, 'a detached runner can be started');
like($intro, qr/POSIX::setsid/, 'the start takes its own session');
like($intro, qr/pid     => \$pid \+ 0/, 'the progress row carries the pid');
like($intro, qr/music_intro_runner_alive\(\$running\)/, 'the status paths ask whether the runner lives');
like($intro, qr/POSIX::_exit\(0\) if \$role eq 'exit'/, 'the intermediate child exits before exec');
unlike($intro, qr/POSIX::_exit\(0\) unless defined \$grandchild/, 'the inverted condition is gone');
like($intro, qr/waitpid\(\$pid, 0\)/, 'the parent waits for the intermediate only');
like($intro, qr/sub _music_intro_fork_action\(/, 'the fork role is a named helper');

my $runner = read_file("$root/scripts/intro_detect_runner.pl");
like($runner, qr/flock\(\$lock, LOCK_EX \| LOCK_NB\)/, 'one runner per folder');
like($runner, qr/manager_killer/, 'the runner explains why the killer leaves it alone');
like($runner, qr/music_intro_detector_run\(\$folder, \$\$, \$file, \$credits_only, \$priority, \$chapters_only\)/,
	'it runs the shared detector with its pid and the playing file');
like($runner, qr/'--priority'/, 'the runner accepts the playing file');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_intro_detector_run/, 'the shared body is in the domain map');
like($loader, qr/music_intro_priority_detect/, 'the quick pass is in the domain map');
like($loader, qr/music_intro_episode_files/, 'the folder lister is in the domain map');
like($loader, qr/music_intro_runner_start/, 'the runner start is in the domain map');
like($loader, qr/music_intro_runner_alive/, 'and the liveness check');
like($loader, qr/_music_intro_fork_action/, 'the fork role helper is in the domain map');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/does not stop it/, 'the help says a restart does not stop the scan');
like($help, qr/first playback can draw Skip Intro/, 'the help promises the first playback can skip');

done_testing();
