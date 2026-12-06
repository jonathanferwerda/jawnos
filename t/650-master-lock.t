# tests-for: jawn
# covers:    One master per machine is a kernel lock, not a query. A launch that
#           cannot reach a busy master (restart_commit blocks the loop) must
#           still be refused, the fallback must name this checkout's master and
#           not the tree's boot stamp, and a stale/foreign pid must not block a
#           real start.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use Fcntl qw/LOCK_EX/;
use POSIX qw/_exit/;
use Time::HiRes qw/sleep/;
use RepoSource;
use JawnOS::Platform ();

my $root = repo_root();
my $src  = read_file("$root/jawn");

# --- the helpers are self-contained and testable ----------------------------
my ($guard_sub) = $src =~ /(sub master_guard \{.*?\n\})/s;
ok($guard_sub, 'master_guard is one self-contained sub');
my ($lock_sub) = $src =~ /(sub master_lock_take \{.*?\n\})/s;
ok($lock_sub, 'master_lock_take is one self-contained sub');
my ($ours_sub) = $src =~ /(sub pid_is_our_master \{.*?\n\})/s;
ok($ours_sub, 'pid_is_our_master is one self-contained sub');

my $pkg = 'JawnOS::Test::MasterLock';
{
	my $code = "package $pkg;\n"
		. "use Fcntl qw/F_GETFD F_SETFD FD_CLOEXEC LOCK_EX LOCK_NB/;\n"
		. "$lock_sub\n$ours_sub\n$guard_sub\n1;\n";
	my $ok = eval $code;
	is($@, '', 'the extracted guard compiles under strict');
	ok($ok, 'and loads');
}
my $guard = $pkg->can('master_guard');
my $take  = $pkg->can('master_lock_take');
my $ours  = $pkg->can('pid_is_our_master');
ok($guard && $take && $ours, 'the harness can call each helper');

# --- the lock is first, and a held lock is another master --------------------
my @order;
my $g = $guard->(
	lock  => sub { push @order, 'lock';  return ('FH') },
	watch => sub { push @order, 'watch'; return 1 },
	pid   => sub { push @order, 'pid';   return '4242' },
	alive => sub { 1 },
	ours  => sub { 1 },
);
is($g->{'exit'}, 3, 'a serving master still stands the launch down');
is($g->{'why'}, 'Another jawn is already running', 'with the watch-socket reason');
is_deeply(\@order, [ 'lock', 'watch' ], 'the lock is taken before the watch query');
is($g->{'lock'}, 'FH', 'the acquired lock is handed back so the caller can keep it');

@order = ();
$g = $guard->(
	lock  => sub { push @order, 'lock'; return (undef) },
	watch => sub { push @order, 'watch'; return 0 },
	pid   => sub { push @order, 'pid';   return '4242' },
	alive => sub { 1 },
	ours  => sub { 1 },
);
is($g->{'exit'}, 3, 'a held lock stands the launch down');
is($g->{'why'}, 'Another jawn already holds the master lock', 'and names the lock');
is_deeply(\@order, ['lock'], 'the serving checks are never reached when the lock is held');

# --- a busy master: the watch times out, the pid fallback answers -----------
@order = ();
$g = $guard->(
	lock  => sub { push @order, 'lock';  return ('FH') },
	watch => sub { push @order, 'watch'; return 0 },
	pid   => sub { push @order, 'pid';   return "4242\n" },
	alive => sub { 1 },
	ours  => sub { 1 },
);
is($g->{'exit'}, 3, 'a live master that cannot answer still stands the launch down');
like($g->{'why'}, qr/Another jawn's master \(pid 4242\) is alive/,
	'the fallback names the master');
is_deeply(\@order, [ 'lock', 'watch', 'pid' ],
	'the fallback runs only after the watch query times out');

# --- a stale or foreign pid does not block ----------------------------------
$g = $guard->(
	lock => sub { ('FH') }, watch => sub { 0 }, pid => sub { '4242' },
	alive => sub { 0 }, ours => sub { 1 },
);
is($g->{'exit'}, 0, 'a dead pid does not block a start');

$g = $guard->(
	lock => sub { ('FH') }, watch => sub { 0 }, pid => sub { '4242' },
	alive => sub { 1 }, ours => sub { 0 },
);
is($g->{'exit'}, 0, 'a live pid that is not this checkout\'s master does not block');

$g = $guard->(
	lock => sub { ('FH') }, watch => sub { 0 }, pid => sub { '' },
	alive => sub { 1 }, ours => sub { 1 },
);
is($g->{'exit'}, 0, 'no master pid record does not block');

$g = $guard->(
	lock => sub { ('FH') }, watch => sub { 0 }, pid => sub { "nonsense\n" },
	alive => sub { 1 }, ours => sub { 1 },
);
is($g->{'exit'}, 0, 'a malformed pid record does not block');

# --- an unopenable lock path is a broken home, not a second master ----------
{
	local $SIG{'__WARN__'} = sub { };
	$g = $guard->(
		lock  => sub { return (undef, 'cannot open /nope: Permission denied') },
		watch => sub { 0 }, pid => sub { '' },
		alive => sub { 0 }, ours => sub { 0 },
	);
	is($g->{'exit'}, 0, 'an unwritable lock path does not wedge the first start');
}

# --- the master verifier is scoped to this checkout -------------------------
my $repo    = '/srv/jawnos';
my $own     = "$repo/jawn";
my $is_ours = sub {
	my (%o) = @_;
	return $ours->(4242, %o, root => $repo, script => $own);
};

is($is_ours->(cmdline => sub { '/usr/bin/perl /srv/jawnos/jawn' },
	cwd => sub { $repo }), 1, 'this checkout\'s master is recognized');
is($is_ours->(cmdline => sub { '/usr/bin/perl -w /srv/jawnos/jawn' },
	cwd => sub { $repo }), 1, 'interpreter flags do not hide it');
is($is_ours->(cmdline => sub { '/usr/bin/perl /srv/jawnos/jawn' },
	cwd => sub { undef }), 1, 'without /proc cwd, the absolute script still proves it');
is($is_ours->(cmdline => sub { '/usr/bin/perl /srv/jawnos/.worktrees/x/jawn' },
	cwd => sub { '/srv/jawnos/.worktrees/x' }), 0, 'another checkout\'s master is not');
is($is_ours->(cmdline => sub { '/usr/bin/perl /srv/jawnos/perl/President.pl' },
	cwd => sub { $repo }), 0, 'the tree is not the master');
is($is_ours->(cmdline => sub { 'vim jawn' },
	cwd => sub { $repo }), 0, 'an unrelated command mentioning jawn is not');
is($is_ours->(cmdline => sub { '/usr/bin/perl /other/jawn' },
	cwd => sub { undef }), 0, 'a different absolute script is not');

# --- the real lock: held across processes, released on exit -----------------
SKIP: {
	skip 'no fork on this platform', 3 unless JawnOS::Platform::use_fork();
	my $dir  = tempdir(CLEANUP => 1);
	my $path = "$dir/master.lock";
	my $held = fork();
	die "fork: $!" unless defined $held;
	if (!$held) {
		open(my $fh, '>>', $path) or _exit(1);
		flock($fh, LOCK_EX) or _exit(2);
		open(my $ready, '>', "$dir/ready") or _exit(3);
		close $ready;
		sleep 10;
		_exit(0);
	}
	for (1 .. 200) {
		last if -e "$dir/ready";
		sleep 0.02;
	}
	my ($fh, $error) = $take->($path);
	ok(!$fh, 'a lock held by another process is refused');
	is($error, undef, 'a held lock is not confused with an unopenable path');
	kill 'TERM', $held;
	waitpid($held, 0);
	($fh, $error) = $take->($path);
	ok($fh, 'the lock is available once its holder is gone');
	close $fh if $fh;
}

# --- source shape -----------------------------------------------------------
like($src, qr/\.jawnos-master\.lock/,
	'the lock file is outside the ~/.president wipe');
like($src, qr/flock\(\$lock, LOCK_EX \| LOCK_NB\)/,
	'the master lock is non-blocking and exclusive');
my $guard_call_at = index($src, 'my $master_gate = &master_guard();');
my $wipe_at       = index($src, "my \$dump_dir = &home('~/.president');");
ok($guard_call_at >= 0 && $wipe_at > $guard_call_at,
	'the gate runs before the ~/.president wipe');
my $pid_write_at = index($src, "write_file(&home('~/.president/master.pid'), \$\$);");
ok($pid_write_at > $wipe_at, 'the master pid is written after the wipe');
my $pid_read_at = index($src, "my \$file = &home('~/.president/master.pid');");
ok($pid_read_at >= 0, 'the fallback reads ~/.president/master.pid');
my ($guard_body) = $src =~ /(sub master_guard \{.*?\n\})/s;
unlike($guard_body, qr/\.president\/pid/,
	'the guard does not read the tree boot stamp ~/.president/pid');

done_testing();
