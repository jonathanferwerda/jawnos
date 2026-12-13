# tests-for: scripts/coding_land_audit.pl
# covers:    the read-only landing audit. A worktree whose branch is ahead of
#           the trunk is reported with its path, branch, count and newest
#           subject; a clean worktree is not; the text and --json forms agree,
#           and the audit changes nothing (the worktree and branch survive).

use strict;
use warnings;
use utf8;

use FindBin;
use File::Temp qw(tempdir);
use File::Slurp qw(write_file);
use JSON::PP ();
use Test::More;

my $script = "$FindBin::Bin/../scripts/coding_land_audit.pl";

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

sub capture {
	my @cmd = @_;
	open(my $fh, '-|', @cmd) or return ('', 0);
	local $/;
	my $out = <$fh>;
	close $fh;
	$out = '' unless defined $out;
	return ($out, ($? == 0) ? 1 : 0);
}

my $dir = tempdir(CLEANUP => 1);
must_run('git', 'init', '-q', $dir);
must_run('git', '-C', $dir, 'config', 'user.name', 'JawnOS test');
must_run('git', '-C', $dir, 'config', 'user.email', 'test@jawnos.invalid');
must_run('git', '-C', $dir, 'config', 'commit.gpgsign', 'false');
write_file("$dir/base.txt", "base\n");
must_run('git', '-C', $dir, 'add', 'base.txt');
must_run('git', '-C', $dir, 'commit', '-q', '-m', 'base');
must_run('git', '-C', $dir, 'update-ref', 'refs/remotes/origin/working', 'HEAD');

# one worktree with a commit the trunk does not have, one sitting on the trunk
must_run('git', '-C', $dir, 'worktree', 'add', '-q', '-b', 'agent/coding-one',
	"$dir/.worktrees/coding-one", 'origin/working');
write_file("$dir/.worktrees/coding-one/one.txt", "one\n");
must_run('git', '-C', "$dir/.worktrees/coding-one", 'add', 'one.txt');
must_run('git', '-C', "$dir/.worktrees/coding-one", 'commit', '-q', '-m', 'queue me');

must_run('git', '-C', $dir, 'worktree', 'add', '-q', '-b', 'agent/coding-clean',
	"$dir/.worktrees/coding-clean", 'origin/working');

my ($json, $ok) = capture($^X, $script, '--root', $dir, '--json');
is($ok, 1, 'the audit runs');
my $report = eval { JSON::PP::decode_json($json) };
is(ref $report, 'HASH', 'it answers with one JSON object');
is($report->{'count'}, 1, 'one branch is ahead of the trunk');
my ($row) = @{ $report->{'rows'} || [] };
is($row->{'branch'}, 'agent/coding-one', 'the branch is named');
is($row->{'ahead'}, 1, 'with the number of commits ahead');
is($row->{'subject'}, 'queue me', 'and the newest subject');
like($row->{'path'}, qr{/\.worktrees/coding-one$}, 'and the worktree path');
is($report->{'trunk'}, 'origin/working', 'the trunk it compared against is named');

my ($text) = capture($^X, $script, '--root', $dir);
like($text, qr/^1 unqueued branch under/, 'the text form starts with the count');
like($text, qr/agent\/coding-one/, 'names the branch');
unlike($text, qr/agent\/coding-clean/, 'and leaves out a worktree on the trunk');

# the audit is a report: the worktree and the branch are still there
ok(-d "$dir/.worktrees/coding-one", 'the worktree survives the audit');
my ($branches) = capture('git', '-C', $dir, 'branch', '--list', 'agent/coding-one');
like($branches, qr/agent\/coding-one/, 'and so does its branch');

done_testing();
