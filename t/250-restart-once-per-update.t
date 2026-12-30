# tests-for: perl/control.pl lib/JawnOS/Domain/Git.pm perl/Manager.pl perl/utility_jobs.pl jawn
# covers:    One landing restarts the tree once. The git watcher fast-forwards
#            the tree and then installs extras, Perl modules and system packages
#            before it asks for the restart; a landing's own restart can be
#            accepted and booted in that gap. Asking again stops and boots the
#            same tree a second time, which a connected tab sees as two
#            reconnects (and, on a script change, two reloads). The watcher asks
#            only when no accepted restart already booted the version on disk.
#            Belt and braces: only one utility scheduler runs per machine, only
#            one git watcher pass runs at a time, and the master ignores a
#            status-file restart written before this incarnation began.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Spec;
use File::Slurp qw(read_file);
use RepoSource;

require File::Spec->rel2abs("$FindBin::Bin/../perl/control.pl");

my $root = repo_root();
my $now  = 1_800_000_000;

# An accepted restart that booted v0.1.2600 at $now.
my $booted = { ok => 1, version => '0.1.2600', epoch => $now, source => 'scripts/restart.pl' };

# --- the decision -----------------------------------------------------------
ok( &control::restart_covers($booted, '0.1.2600', $now),
	'a restart that booted this exact tree covers it' );
ok( &control::restart_covers($booted, '0.1.2600', $now - 30),
	'and still covers it when the pass began before that restart' );
is( &control::restart_covers($booted, '0.1.2600', $now + 30), 0,
	'a record older than the pass cannot cover a move the pass has not made' );

is( &control::restart_covers($booted, '0.1.2601', $now), 0,
	'a newer tree on disk is not covered by the old restart' );
is( &control::restart_covers({ %$booted, ok => 0 }, '0.1.2600', $now), 0,
	'a refused restart booted nothing, so it covers nothing' );
is( &control::restart_covers({ %$booted, ok => undef }, '0.1.2600', $now), 0,
	'a record that does not say it was accepted is not trusted' );
is( &control::restart_covers({ %$booted, epoch => $now - 1 }, '0.1.2600', $now), 0,
	'a restart from before the pass began does not cover the move' );
is( &control::restart_covers({ %$booted, version => undef }, '0.1.2600', $now), 0,
	'a record with no version covers nothing' );
is( &control::restart_covers({ %$booted, epoch => undef }, '0.1.2600', $now), 0,
	'a record with no epoch covers nothing' );
is( &control::restart_covers($booted, '', $now), 0,
	'an unknown tree version is never called covered' );
is( &control::restart_covers($booted, undef, $now), 0,
	'and neither is an undefined one' );
is( &control::restart_covers(undef, '0.1.2600', $now), 0,
	'no record, no coverage' );
is( &control::restart_covers('not a record', '0.1.2600', $now), 0,
	'garbage reads as uncovered, not as an error' );


# --- a status-file restart older than this master ---------------------------
# A restart line written before the master reading it began belongs to the tree
# it already replaced. Honouring it would boot the same tree a second time; a
# deliberate Restart after startup writes a newer mtime and still counts.
ok( &control::status_restart_stale($now - 5, $now),
	'a restart written before this master began is stale' );
is( &control::status_restart_stale($now, $now), 0,
	'a restart written as the master began (same second) is honoured' );
is( &control::status_restart_stale($now + 5, $now), 0,
	'a later, deliberate restart is honoured' );
is( &control::status_restart_stale(0, $now), 0,
	'an unknown status mtime is never called stale' );
is( &control::status_restart_stale(undef, $now), 0,
	'and neither is an undefined one' );
is( &control::status_restart_stale($now - 5, 0), 0,
	'with no master start, nothing is stale' );


# --- the watcher uses it ----------------------------------------------------
my $git = read_file("$root/lib/JawnOS/Domain/Git.pm");
my $manager = read_file("$root/perl/Manager.pl");

like($manager, qr/require '\.\/perl\/control\.pl';/,
	'the app loads the restart record reader, so a lazy domain module may call it');

like($git, qr/my \$watch_started = int\(time\);/,
	'the watcher records when the pass began');
like($git, qr/require '\.\/perl\/control\.pl';/,
	'and reads the restart record through the control module');
like($git, qr/restart_covers\(\$last_restart, \$tree_version, \$watch_started\)/,
	'it asks the one decision whether an accepted restart already covers the tree');
like($git, qr/my \$tree_version = '';.*?open\(my \$vfh, '<', '\.\/VERSION'\)/s,
	'and compares against the VERSION now on disk, not a cached one');
like($git, qr/is already running \(v\$tree_version, restart recorded by \$by\); not asking again/,
	'a covered move is logged, naming the restart that covered it');

my $guard_at = index($git, 'restart_covers(');
my $ask_at   = index($git, "restart_request('the git watcher moved the tree");
ok($guard_at >= 0, 'the guard is in the watcher');
ok($ask_at > $guard_at, 'and it runs before the restart is requested');
like($git, qr/LandQueue::landing_restart_plan/,
	'the watcher classifies the pulled paths with the shared lander rule');
like($git, qr/touch_asset_revision/,
	'and marks an asset-only move instead of restarting');
my $skip_at = index($git, 'LandQueue::landing_restart_plan');
ok($skip_at >= 0 && $skip_at < $guard_at,
	'the no-restart decision runs before the restart guard');

# The guard sits after the installs: those are the slow step the race lives in.
my $installs_at = index($git, "install_system_dependencies('.')");
ok($installs_at >= 0 && $guard_at > $installs_at,
	'and after the installs that open the race window');

# The engine is a build artifact too: the pull may change engine/ while the
# staged binary stays behind, so the watcher restages it before the restart.
my $engine_at = index($git, "build_engine.pl', '--if-stale'");
ok($engine_at >= 0, 'the watcher restages a stale audio engine');
ok($engine_at > $installs_at, 'after the installs, like the other artifacts');
ok($engine_at < $ask_at, 'and before it asks for the restart');

# The video engine is staged the same way, but only on a machine that already
# has a binary, so a server never pays for a build it does not use.
my $video_at = index($git, "build_video.pl', '--if-stale'");
ok($video_at >= 0, 'the watcher restages a stale video engine');
ok($video_at > $installs_at, 'after the installs, like the other artifacts');
ok($video_at < $ask_at, 'and before it asks for the restart');
like($git, qr/-x '\.\/perl\/video\/jawn-video'.*?build_video\.pl/s,
	'and only when a video binary is already staged');

# The grep prefilter is optional too, built when cargo is present or a helper
# is already staged.
my $grep_at = index($git, "build_grep.pl', '--if-stale'");
ok($grep_at >= 0, 'the watcher restages a stale grep helper');
ok($grep_at > $installs_at, 'after the installs, like the other artifacts');
ok($grep_at < $ask_at, 'and before it asks for the restart');
like($git, qr/rust_cargo \|\| -x '\.\/perl\/grep\/jawnos-grep'.*?build_grep\.pl/s,
	'and builds when cargo is present or a helper is already staged');

# The web/UI engine hosts are staged the same way, only where one is already
# present so a server never pays for a Wayland host it does not run.
my $web_at = index($git, "build_web.pl', '--if-stale'");
ok($web_at >= 0, 'the watcher restages the web/UI engine hosts');
ok($web_at > $installs_at && $web_at < $ask_at,
	'after the installs and before the restart');
like($git, qr/-x '\.\/perl\/web\/jawn-web' \|\| -x '\.\/perl\/ui\/jawn-ui-host'.*?build_web\.pl/s,
	'and only when a web or UI host is already staged');

# The jawnql database engine is a per-machine Rust workspace build too: a pull
# that changes engine/crates/jawnql-* rebuilds it wherever cargo is present or
# a staged artifact already exists under perl/jawnql.
my $jawnql_at = index($git, "build_jawnql.pl', '--if-stale'");
ok($jawnql_at >= 0, 'the watcher restages a stale jawnql engine');
ok($jawnql_at > $installs_at && $jawnql_at < $ask_at,
	'after the installs and before the restart');
like($git, qr/(?:rust_cargo \|\| -x '\.\/perl\/jawnql\/jawnql').*?build_jawnql\.pl/s,
	'and builds when cargo is present or an artifact is already staged');

# The jawn-utility controller binary is a per-machine Rust build too: a pull
# that changes engine/crates/jawn-utility restages it wherever cargo is present
# or a staged binary already exists under perl/jawn-utility.
my $utility_at = index($git, "build_jawn_utility.pl', '--if-stale'");
ok($utility_at >= 0, 'the watcher restages a stale jawn-utility binary');
ok($utility_at > $installs_at && $utility_at < $ask_at,
	'after the installs and before the restart');
like($git, qr/(?:rust_cargo \|\| -x '\.\/perl\/jawn-utility\/jawn-utility').*?build_jawn_utility\.pl/s,
	'and builds when cargo is present or a utility binary is already staged');

# whisper.cpp's Vulkan build is external but still restaged when this machine
# has built one (the marker exists) and the checkout is present.
my $whisper_at = index($git, "whisper_build.pl', '--if-stale'");
ok($whisper_at >= 0, 'the watcher restages a stale whisper Vulkan build');
ok($whisper_at > $installs_at && $whisper_at < $ask_at,
	'after the installs and before the restart');
like($git, qr/whisper-vulkan\.json.*?whisper_build\.pl/s,
	'and only when this machine has a whisper Vulkan marker');

# The SCO helper and the desktop compositor are per-machine builds too: a pull
# restages each when a binary is already staged and a C source moved.
my $sco_at = index($git, "build_sco.pl', '--if-stale'");
ok($sco_at >= 0, 'the watcher restages a stale SCO helper');
ok($sco_at > $installs_at, 'after the installs, like the other artifacts');
ok($sco_at < $ask_at, 'and before it asks for the restart');
like($git, qr/-x '\.\/perl\/sco\/sco_helper'.*?build_sco\.pl/s,
	'and only when a SCO helper is already staged');

my $compositor_at = index($git, "build.sh', '--if-stale'");
ok($compositor_at >= 0, 'the watcher restages a stale compositor');
ok($compositor_at > $installs_at, 'after the installs');
ok($compositor_at < $ask_at, 'and before it asks for the restart');
like($git, qr/-x '\.\/desktop\/compositor\/build\/jawnos-compositor'.*?build\.sh/s,
	'and only when a compositor is already staged');

my $lock_at = index($git, "build-lock.sh', '--if-stale'");
ok($lock_at >= 0, 'the watcher restages a stale lock surface');
ok($lock_at > $installs_at && $lock_at < $ask_at,
	'after the installs and before the restart');
like($git, qr/-x '\.\/desktop\/compositor\/build\/jawnos-lock-ui'.*?build-lock\.sh/s,
	'and only when a lock surface is already staged');

unlike($git, qr/, restarting\\n/, 'the move no longer promises a restart it may not ask for');

# --- the watcher cannot run two passes at once ------------------------------
like($git, qr/git-watch\.lock/,
	'the watcher locks ~/.president/git-watch.lock');
like($git, qr/flock\(\$lock, LOCK_EX \| LOCK_NB\)/,
	'taking a non-blocking exclusive watcher lock');
my $watcher_lock_at = index($git, 'git-watch.lock');
my $first_pull_at   = index($git, 'git_repo_update({ repo');
ok($watcher_lock_at >= 0 && $first_pull_at > $watcher_lock_at,
	'the watcher lock is taken before the first pull');
like($git, qr/standing down/,
	'a second pass stands down instead of pulling again');

# --- one utility scheduler --------------------------------------------------
my $utility = read_file("$root/perl/utility_jobs.pl");
like($utility, qr/utility\.lock/,
	'the utility scheduler locks ~/.president/utility.lock');
like($utility, qr/flock\(\$lock, LOCK_EX \| LOCK_NB\)/,
	'taking a non-blocking exclusive scheduler lock');
like($utility, qr/our \$utility_lock;/,
	'the lock handle is kept in a package variable for the process lifetime');
like($utility, qr/another utility scheduler already holds .*?this one will do no work.*?return;/s,
	'a duplicate scheduler logs once and returns before doing work');
my $scheduler_lock_at = index($utility, 'unless (flock($lock, LOCK_EX | LOCK_NB))');
my $scheduler_loop_at = index($utility, 'Mojo::IOLoop->recurring(5 => sub {');
ok($scheduler_lock_at >= 0 && $scheduler_loop_at > $scheduler_lock_at,
	'and the lock is taken before the scheduler loop starts');
my $scheduler_watcher_at = index($utility, '$gb::utility_functions_watcher = 1;');
ok($scheduler_lock_at >= 0 && $scheduler_watcher_at > $scheduler_lock_at,
	'and before the scheduler is marked running');

# --- the master ignores a restart left by the previous tree -----------------
my $jawn = read_file("$root/jawn");
like($jawn, qr/my \$master_start = time;/,
	'the master records when this incarnation began');
like($jawn, qr/\(stat\(\$status_file\)\)\[9\]/,
	'and reads the status file mtime');
like($jawn, qr/status_restart_stale\(\$f_status_mtime, \$master_start\)/,
	'ignoring a status restart older than its own start');
like($jawn, qr/write_file\(\$status_file, 'good'\);.*?\$file_restart = 0;/s,
	'a stale restart is cleared to good and skipped');

# --- syntax -----------------------------------------------------------------
my $control_syntax = `$^X -c "$root/perl/control.pl" 2>&1`;
like($control_syntax, qr/syntax OK/, 'control.pl compiles');
my $git_syntax = `cd "$root" && $^X -Ilib -c lib/JawnOS/Domain/Git.pm 2>&1`;
like($git_syntax, qr/syntax OK/, 'Git.pm compiles');
my $utility_syntax = `cd "$root" && $^X -c perl/utility_jobs.pl 2>&1`;
like($utility_syntax, qr/syntax OK/, 'utility_jobs.pl compiles');
my $jawn_syntax = `cd "$root" && $^X -c jawn 2>&1`;
like($jawn_syntax, qr/syntax OK/, './jawn compiles');

done_testing();
