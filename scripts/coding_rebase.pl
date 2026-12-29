#!/usr/bin/perl

# coding_rebase.pl - bring the Coding agent's worktree branch onto the trunk.
#
#   perl scripts/coding_rebase.pl [--onto origin/working] [--no-fetch]
#   perl scripts/coding_rebase.pl --continue
#   perl scripts/coding_rebase.pl --abort
#
# The landing queue refuses a branch whose merge conflicts with the trunk and
# tells the agent to rebase; the Coding agent's `run` tool allows perl scripts
# but never `git rebase` itself (a write to history it cannot review). This is
# that one sanctioned write, bounded to the worktree the agent is in:
#
#   rebase    fetch the trunk (best effort) and `git rebase` onto it
#   conflict  leave the rebase in place and name the unmerged files; resolve
#             them with read/patch, then run --continue
#   --continue stages nothing new: it refuses while any file is still unmerged,
#             then resumes with the editor disabled
#   --abort   puts the branch back exactly as it was before the rebase
#
# It refuses the primary checkout (a rebase there moves every agent's tree), a
# dirty tree (a rebase would carry or lose the work), and it never pushes,
# restarts or touches another worktree.

use strict;
use warnings;
use utf8;

use Getopt::Long qw(GetOptions);
use JSON::PP ();

# Git output (branch names, commit subjects, paths) is arbitrary Unicode:
# encode character strings on the way out instead of warning "Wide character in print".
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt = (
	'onto'     => 'origin/working',
	'fetch'    => 1,
	'continue' => 0,
	'abort'    => 0,
	'json'     => 0,
);
GetOptions(
	\%opt,
	'onto=s', 'fetch!', 'continue', 'abort', 'json', 'help|h',
) or usage(2);
usage(0) if $opt{'help'};
usage(2) if @ARGV;
usage(2) if $opt{'continue'} && $opt{'abort'};

sub usage {
	my ($code) = @_;
	my $out = $code ? \*STDERR : \*STDOUT;
	print $out "usage: perl scripts/coding_rebase.pl [--onto REF] [--no-fetch]\n"
		. "       perl scripts/coding_rebase.pl --continue | --abort\n";
	exit $code;
}

# A list-form run: no shell, and the caller's paths never become words.
sub run {
	my @cmd = @_;
	open(my $fh, '-|', @cmd) or return ('', 0);
	local $/;
	my $out = <$fh>;
	close $fh;
	$out = '' unless defined $out;
	return ($out, ($? == 0) ? 1 : 0);
}

sub say_out {
	my ($text) = @_;
	print $text;
	print "\n" unless $text =~ /\n\z/;
}

sub finish {
	my ($code, $payload) = @_;
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode($payload), "\n";
	}
	else {
		say_out($payload->{'message'} // $payload->{'error'} // '');
	}
	exit $code;
}

# The repository the caller is in. A bare repo or no repo is not this tool's
# business.
my ($root, $ok) = run('git', 'rev-parse', '--show-toplevel');
$root =~ s/\s+$//;
finish(2, { ok => 0, error => 'not inside a git checkout' }) unless $ok && length $root;

# The primary checkout is the first worktree git lists. A rebase there would
# move every agent's history; only a linked worktree is the agent's to rewrite.
my ($worktrees) = run('git', '-C', $root, 'worktree', 'list', '--porcelain');
my @paths = $worktrees =~ /^worktree\s+(.+)$/mg;
if (@paths > 1 && $paths[0] eq $root) {
	finish(2, {
		ok    => 0,
		error => 'this is the primary checkout; a rebase belongs in the conversation worktree',
	});
}

# In a linked worktree `.git` is a file pointing at the real git dir, so ask
# git for it rather than looking for a directory that is not there.
my ($gitdir) = run('git', '-C', $root, 'rev-parse', '--git-dir');
$gitdir =~ s/\s+$//;
$gitdir = "$root/$gitdir" if length $gitdir && $gitdir !~ m{^(?:/|[A-Za-z]:[\\/])};
my $in_progress = ($gitdir && (-d "$gitdir/rebase-merge" || -d "$gitdir/rebase-apply")) ? 1 : 0;

if ($opt{'abort'}) {
	finish(2, { ok => 0, error => 'no rebase is in progress' }) unless $in_progress;
	my ($out, $ok_abort) = run('git', '-C', $root, 'rebase', '--abort');
	finish($ok_abort ? 0 : 1, {
		ok      => $ok_abort ? 1 : 0,
		aborted => $ok_abort ? 1 : 0,
		message => $ok_abort ? 'rebase aborted; the branch is back where it was' : ('rebase --abort failed: ' . $out),
	});
}

if ($opt{'continue'}) {
	finish(2, { ok => 0, error => 'no rebase is in progress' }) unless $in_progress;
	my ($unmerged) = run('git', '-C', $root, 'diff', '--name-only', '--diff-filter=U');
	my @unmerged = grep { length } split /\n/, $unmerged;
	if (@unmerged) {
		# The agent resolved the files with patch/write, but git still calls
		# them unmerged until they are staged. Refuse a file that still carries
		# a marker, then stage the rest; the agent never runs git add itself.
		my @marked;
		foreach my $file (@unmerged) {
			open(my $fh, '<', "$root/$file") or next;
			local $/;
			my $text = <$fh>;
			close $fh;
			$text = '' unless defined $text;
			push @marked, $file if $text =~ /^(?:<<<<<<<|=======|>>>>>>>)/m;
		}
		if (@marked) {
			finish(1, {
				ok       => 0,
				conflict => 1,
				files    => \@marked,
				error    => 'conflict markers remain: ' . join(', ', @marked),
				message  => 'conflict markers remain in ' . join(', ', @marked)
					. ': remove them, then run --continue',
			});
		}
		my ($add_out, $added) = run('git', '-C', $root, 'add', '-A', '--', @unmerged);
		finish(1, { ok => 0, error => 'could not stage the resolved files: ' . $add_out })
			unless $added;
	}
	my ($out, $ok_cont) = run('git', '-C', $root, '-c', 'core.editor=true', 'rebase', '--continue');
	my ($unmerged2) = run('git', '-C', $root, 'diff', '--name-only', '--diff-filter=U');
	my @unmerged2 = grep { length } split /\n/, $unmerged2;
	if (!$ok_cont && @unmerged2) {
		finish(1, {
			ok      => 0,
			error   => 'the next commit conflicts too: ' . join(', ', @unmerged2),
			files   => \@unmerged2,
			message => 'resolve these files, then run --continue again: ' . join(', ', @unmerged2),
		});
	}
	finish($ok_cont ? 0 : 1, {
		ok      => $ok_cont ? 1 : 0,
		message => $ok_cont ? 'rebase continued and finished' : ('rebase --continue failed: ' . $out),
	});
}

# A rebase rewrites the commits it carries; uncommitted work would either ride
# into them or be stranded. Refuse and name it, exactly as the queue does.
my ($dirty) = run('git', '-C', $root, 'status', '--porcelain', '--untracked-files=no');
my @dirty = grep { length } split /\n/, $dirty;
if (@dirty) {
	my @names = map { my $line = $_; substr($line, 3) } @dirty;
	finish(1, {
		ok      => 0,
		error   => 'the worktree has uncommitted work',
		files   => \@names,
		message => 'commit or discard the uncommitted files first: ' . join(', ', @names),
	});
}

finish(2, { ok => 0, error => 'a rebase is already in progress; use --continue or --abort' })
	if $in_progress;

my $onto = $opt{'onto'};
if ($opt{'fetch'}) {
	# Best effort: a machine with no remote (a fixture, an offline laptop) uses
	# the local trunk ref it already has.
	my ($fetch_out, $fetched) = run('git', '-C', $root, 'fetch', 'origin', 'working');
	$onto = 'FETCH_HEAD' if $fetched && $onto eq 'origin/working';
}

my ($base_before) = run('git', '-C', $root, 'rev-parse', '--short', 'HEAD');
my ($out, $ok_rebase) = run('git', '-C', $root, '-c', 'core.editor=true', 'rebase', $onto);
my ($unmerged) = run('git', '-C', $root, 'diff', '--name-only', '--diff-filter=U');
my @unmerged = grep { length } split /\n/, $unmerged;
if (!$ok_rebase && @unmerged) {
	finish(1, {
		ok       => 0,
		conflict => 1,
		files    => \@unmerged,
		error    => 'conflict at: ' . join(', ', @unmerged),
		message  => 'rebase paused at a conflict: ' . join(', ', @unmerged)
			. '. Resolve them with read/patch, then run perl scripts/coding_rebase.pl --continue; --abort undoes the rebase.',
	});
}

my ($base_after) = run('git', '-C', $root, 'rev-parse', '--short', 'HEAD');
my $message = $ok_rebase
	? "rebased onto $onto ($base_before -> $base_after)"
	: ('rebase failed: ' . $out);
finish($ok_rebase ? 0 : 1, {
	ok      => $ok_rebase ? 1 : 0,
	onto    => $onto,
	before  => $base_before,
	after   => $base_after,
	message => $message,
});
