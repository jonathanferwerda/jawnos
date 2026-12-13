# tests-for: scripts/coding_rebase.pl
# covers:    the Coding agent's sanctioned rebase. It fetches or uses the local
#           trunk, rebases the conversation branch, stops on a conflict and
#           names the files; --continue stages the resolved files and finishes;
#           --abort puts the branch back; a dirty tree is refused; it never
#           touches the primary checkout. No push, no restart.

use strict;
use warnings;
use utf8;

use FindBin;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use Cwd qw(getcwd);
use Test::More;

my $script = "$FindBin::Bin/../scripts/coding_rebase.pl";
ok(-f $script, 'the rebase helper is checked in') or BAIL_OUT('missing script');
ok(-x $script, 'and is executable');

my $have_git = 0;
{
	local $/;
	if (open(my $g, '-|', 'git', '--version')) {
		$have_git = 1 if <$g>;
		close $g;
	}
}
plan skip_all => 'git is not installed' unless $have_git;

sub must_run {
	system(@_) == 0 or die "command failed: @_\n";
}

# A repository whose agent/x branch and origin/working both change f.txt, so the
# rebase stops at a conflict. Returns the directory.
sub make_repo {
	my $dir = tempdir(CLEANUP => 1);
	must_run('git', 'init', '-q', $dir);
	must_run('git', '-C', $dir, 'config', 'user.name', 'JawnOS test');
	must_run('git', '-C', $dir, 'config', 'user.email', 'test@jawnos.invalid');
	must_run('git', '-C', $dir, 'config', 'commit.gpgsign', 'false');
	write_file("$dir/f.txt", "base\n");
	write_file("$dir/g.txt", "keep\n");
	must_run('git', '-C', $dir, 'add', '.');
	must_run('git', '-C', $dir, 'commit', '-q', '-m', 'base');
	must_run('git', '-C', $dir, 'update-ref', 'refs/remotes/origin/working', 'HEAD');
	must_run('git', '-C', $dir, 'checkout', '-q', '-b', 'agent/x');
	write_file("$dir/f.txt", "agent\n");
	must_run('git', '-C', $dir, 'commit', '-q', '-am', 'agent');
	must_run('git', '-C', $dir, 'checkout', '-q', '--detach', 'HEAD~1');
	write_file("$dir/f.txt", "trunk\n");
	must_run('git', '-C', $dir, 'commit', '-q', '-am', 'trunk');
	must_run('git', '-C', $dir, 'update-ref', 'refs/remotes/origin/working', 'HEAD');
	must_run('git', '-C', $dir, 'checkout', '-q', 'agent/x');
	return $dir;
}

sub rebase {
	my ($dir, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my $out = `$^X "$script" @args 2>&1`;
	my $rc = $? >> 8;
	chdir $cwd or die "chdir $cwd: $!";
	return ($rc, defined $out ? $out : '');
}

# ---- conflict, resolve, continue -------------------------------------------
{
	my $dir = make_repo();
	my ($rc, $out) = rebase($dir, '--no-fetch');
	is($rc, 1, 'a conflicting rebase stops');
	like($out, qr/rebase paused at a conflict: f\.txt/, 'and names the conflicted file');
	like($out, qr/--continue/, 'and says how to finish');
	ok(-d "$dir/.git/rebase-merge" || -d "$dir/.git/rebase-apply", 'the rebase is left in progress');

	write_file("$dir/f.txt", "merged\n");
	my ($crc, $cout) = rebase($dir, '--continue');
	is($crc, 0, '--continue finishes once the file is resolved') or diag($cout);
	is(read_file("$dir/f.txt"), "merged\n", 'the resolved content is what landed');
	my $log = `git -C "$dir" log --oneline -2 2>&1`;
	like($log, qr/ agent/, 'the branch commit is on top');
	like($log, qr/ trunk/, 'and the trunk commit is under it');
}

# ---- a marker left in the file is refused ----------------------------------
{
	my $dir = make_repo();
	rebase($dir, '--no-fetch');
	write_file("$dir/f.txt", "<<<<<<< HEAD\ntrunk\n=======\nagent\n>>>>>>> x\n");
	my ($rc, $out) = rebase($dir, '--continue');
	is($rc, 1, 'a file still carrying conflict markers is refused');
	like($out, qr/conflict markers remain/, 'and says so');
	rebase($dir, '--abort');
}

# ---- abort puts the branch back --------------------------------------------
{
	my $dir = make_repo();
	my $before = `git -C "$dir" rev-parse HEAD`;
	rebase($dir, '--no-fetch');
	my ($rc, $out) = rebase($dir, '--abort');
	is($rc, 0, '--abort succeeds during a conflict') or diag($out);
	my $after = `git -C "$dir" rev-parse HEAD`;
	is($after, $before, 'and the branch is exactly where it was');
	is(read_file("$dir/f.txt"), "agent\n", 'with its own content');
}

# ---- a dirty tree is refused ------------------------------------------------
{
	my $dir = make_repo();
	write_file("$dir/g.txt", "changed\n");
	my ($rc, $out) = rebase($dir, '--no-fetch');
	is($rc, 1, 'uncommitted work stops the rebase');
	like($out, qr/uncommitted/, 'and says why');
	like($out, qr/g\.txt/, 'naming the file');
}

done_testing();
