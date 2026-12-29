#!/usr/bin/perl

# Sweep agent worktrees that are finished with: landed, clean, unused.
#
# A worktree is scratch, not an archive. Once its branch is merged into the
# trunk the directory is 170 MB of files that exist on origin and in the primary
# checkout, and nothing removes it - git never deletes a worktree. This reports
# what can go and, with --apply, removes it.
#
#   perl scripts/worktree_gc.pl                    # report only (the default)
#   perl scripts/worktree_gc.pl --apply            # remove the safe ones
#   perl scripts/worktree_gc.pl --apply --older-than 6
#   perl scripts/worktree_gc.pl --no-fetch         # judge against the local ref
#
# A worktree is removed only when ALL of these hold:
#   1. it is not the primary checkout and not the worktree you are standing in;
#   2. its work is on origin/<trunk> - by ancestry, or by the subject a rebase
#      and a metadata-only rewrite both preserve;
#   3. no stash is waiting in it and no .shots/AGENT-CHECKPOINT.md is open;
#   4. `git status --porcelain` there is empty (no modified or untracked file);
#   5. no process has its cwd inside it (an agent may still be working);
#   6. it is idle for --older-than hours (default 0: a landed worktree goes at
#      the first sweep that sees it, because the agent that landed is finished
#      with it - the lander deletes its own unless asked to keep one. Pass hours
#      to leave a fresh one alone that long.) Idle is the newer of the directory
#      and the last commit.
# Anything with unfinished work is reported `wip` and kept, whatever its age:
# that is what makes this safe to run while someone is working. Dead
# registrations (the directory is already gone) are pruned in either mode:
# that is bookkeeping, not deletion.
#
# Exit: 0 always unless the repo cannot be read - the report is the product.

use strict;
use warnings;

use Getopt::Long qw(GetOptions);
use FindBin ();
use JSON::PP ();

my %opt = (trunk => 'main', 'older-than' => 0, fetch => 1, apply => 0, remote => 1, 'remote-only' => 0);
GetOptions(
	'trunk=s'       => \$opt{'trunk'},
	'older-than=s'  => \$opt{'older-than'},
	'apply'         => \$opt{'apply'},
	'no-fetch'      => sub { $opt{'fetch'} = 0 },
	'no-remote'     => sub { $opt{'remote'} = 0 },
	'remote-only'   => \$opt{'remote-only'},
	'help'          => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) unless $opt{'older-than'} =~ /^\d+$/;

my $qa_root = ($ENV{'JAWNOS_QA_ROOT'} || (($ENV{'HOME'} || '.') . '/jawnos-qa'));
$qa_root =~ s{/+$}{};
my $warden_root = "$qa_root/warden";

sub capture {
	my @cmd = @_;
	open(my $fh, '-|', @cmd) or return (127, "cannot run @cmd: $!");
	local $/;
	my $out = <$fh>;
	$out = '' unless defined $out;
	close $fh;
	return ($? >> 8, $out);
}

sub git {
	my @args = @_;
	my ($code, $out) = capture('git', @args);
	$out =~ s/\s+$// if defined $out;
	return ($code, $out);
}

# A removed worktree's claim goes with it, so the board does not list a finished
# task as in progress until the TTL. The helper lives beside this script; a
# fixture that has not copied it simply keeps the claim to go stale.
sub release_worktree_claim {
	my ($path) = @_;
	my $helper = "$FindBin::Bin/agent_claim.pl";
	return ('') unless -f $helper;
	my ($rc, $out) = capture($^X, $helper, 'release', '--worktree', $path, '--json');
	return ('') if $rc != 0;
	my $j = eval { JSON::PP->new->decode($out) };
	return ('') unless ref $j eq 'HASH' && ref $j->{'released'} eq 'ARRAY' && @{ $j->{'released'} };
	return (join(', ', @{ $j->{'released'} }));
}

sub say_line { print $_[0], "\n" }

my ($rc, $root) = git('rev-parse', '--show-toplevel');
if ($rc != 0 || !length $root) {
	# A detached shell (or the primary marked bare) still has a git dir; fall
	# back to the first worktree so a broken checkout can still be swept.
	my ($lrc, $list) = git('worktree', 'list', '--porcelain');
	die "worktree_gc: not inside a git worktree\n" if $lrc != 0 || $list !~ /^worktree\s+(.+)$/m;
	$root = $1;
}
chdir $root or die "worktree_gc: chdir $root: $!\n";

my $trunk_ref = "origin/$opt{'trunk'}";
if ($opt{'fetch'}) {
	my ($frc, $fout) = git('fetch', 'origin', '--quiet');
	say_line("# fetch failed, judging against the local $trunk_ref: $fout") if $frc != 0;
}

my ($lrc, $list) = git('worktree', 'list', '--porcelain');
die "worktree_gc: cannot list worktrees\n" if $lrc != 0;

my @records;
my $cur = {};
for my $line (split /\n/, $list) {
	if ($line =~ /^worktree\s+(.+)$/) {
		push @records, $cur if $cur->{'path'};
		$cur = { path => $1 };
	}
	elsif ($line =~ /^HEAD\s+(\S+)$/)      { $cur->{'head'} = $1 }
	elsif ($line =~ /^branch\s+(.+)$/)     { $cur->{'branch'} = $1 }
	elsif ($line =~ /^detached$/)          { $cur->{'detached'} = 1 }
	elsif ($line =~ /^prunable\b(.*)$/)    { $cur->{'prunable'} = 1 }
}
push @records, $cur if $cur->{'path'};

my $primary = $records[0]->{'path'};
my ($here_rc, $here) = git('rev-parse', '--show-toplevel');
$here = ($here_rc == 0 && defined $here) ? $here : '';

sub in_use {
	my ($path) = @_;
	my $slash = "$path/";
	opendir(my $dh, '/proc') or return 0;
	for my $pid (grep { /^\d+$/ } readdir $dh) {
		my $cwd = readlink("/proc/$pid/cwd");
		next unless defined $cwd;
		return 1 if $cwd eq $path || index($cwd, $slash) == 0;
	}
	closedir $dh;
	return 0;
}

my ($removed, $kept, $pruned, $remotes, $locals) = (0, 0, 0, 0, 0);

# The land warden keeps its rescue worktrees under $JAWNOS_QA_ROOT/warden. A
# conflict leaves one mid-rebase with unmerged entries; once its commit is on
# the trunk those entries are residue, not work.
sub is_warden {
	my ($path) = @_;
	return index($path, "$warden_root/") == 0;
}

sub warden_conflict_residue {
	my ($path, $dirty) = @_;
	return 0 unless is_warden($path);
	my (undef, $gd) = git('-C', $path, 'rev-parse', '--git-dir');
	return 0 unless defined $gd && length $gd;
	$gd = "$path/$gd" unless $gd =~ m{^/};
	return 0 unless -d "$gd/rebase-merge" || -d "$gd/rebase-apply";
	my @lines = grep { length } split /\n/, ($dirty // '');
	return 0 unless @lines;
	for my $line (@lines) {
		return 0 unless $line =~ /^(?:UU|AA|DD|AU|UA|DU|UD) /;
	}
	return 1;
}

# The land coordinator writes .shots/LANDED.json in a worktree when its ticket
# lands (gitignored, so the tree stays clean). It names the version, sha and
# moment the work reached the trunk: proof the task is finished that does not
# depend on a rebased commit's subject still matching, and the age of the
# landing rather than a directory mtime the agent may have moved earlier.
sub landed_marker {
	my ($path) = @_;
	my $file = "$path/.shots/LANDED.json";
	return unless -f $file;
	open(my $fh, '<', $file) or return;
	local $/;
	my $j = eval { JSON::PP->new->decode(<$fh> // '') };
	close $fh;
	return ref $j eq 'HASH' ? $j : undef;
}

# A landed marker is proof only for the commit it names: a worktree the agent
# kept working in and landed again still carries the old stamp, and its branch
# is ahead of the landing, so it stays WIP until the new ticket lands. The
# ticket's branch tip (`sha`) is what was rebased into `landed_sha` on the
# trunk; the rebase gives the trunk commit a new hash, so the trunk side is
# what must be an ancestor of the trunk ref.
sub marker_landed {
	my ($marker, $head) = @_;
	my $sha = $marker->{'sha'} // '';
	return 0 unless length $sha && defined $head && $sha eq $head;
	my $landed = $marker->{'landed_sha'} // '';
	return 0 unless length $landed;
	my $trunk = $marker->{'trunk'} // '';
	my $ref = length $trunk ? "origin/$trunk" : $trunk_ref;
	my ($rc) = git('merge-base', '--is-ancestor', $landed, $ref);
	return $rc == 0 ? 1 : 0;
}

# A landed branch's commit is often not an ancestor of the trunk: the gate
# rebases and re-versions it, and a metadata-only rewrite changes every hash
# while keeping the patch. The subject survives all of them, and that is what
# says the work is on the trunk.
sub remote_landed {
	my ($sha, $ref) = @_;
	my ($mrc) = git('merge-base', '--is-ancestor', $sha, $trunk_ref);
	return 1 if $mrc == 0;
	my ($src, $subject) = capture('git', 'log', '-1', '--format=%s', $ref);
	return 0 unless $src == 0 && (defined $subject && length $subject);
	$subject =~ s/^\s*v\d+\.\d+\.\d+\s+-\s+//;
	$subject =~ s/\s+$//;
	return 0 unless length $subject;
	my (undef, $subjects) = capture('git', 'log', $trunk_ref, '--format=%s');
	return (defined $subjects && index($subjects, $subject) >= 0) ? 1 : 0;
}

for my $w ($opt{'remote-only'} ? () : @records) {
	my $path = $w->{'path'};

	if ($w->{'prunable'} || !-d $path) {
		say_line("prune   $path (directory is gone)");
		$pruned++;
		next;
	}
	if ($path eq $primary) {
		say_line("keep    $path (the primary checkout)");
		$kept++;
		next;
	}
	if (length $here && $path eq $here) {
		say_line("keep    $path (you are standing in it)");
		$kept++;
		next;
	}

	my $branch = $w->{'branch'} // '';
	$branch =~ s{^refs/heads/}{};
	my $name = length $branch ? $branch : '(detached)';
	my $head = $w->{'head'} // '';

	if (length $branch && $branch eq $opt{'trunk'}) {
		say_line("keep    $path [$name] (the trunk is checked out here)");
		$kept++;
		next;
	}

	# WIP is decided before age: a worktree with any unfinished work is never a
	# candidate, however long it has sat there. A detached head is judged by its
	# commit, not skipped - an unmerged commit is work like any other.
	# The land coordinator stamps .shots/LANDED.json when a ticket lands; that is
	# the strongest proof, and it survives a subject rewrite or a rebased branch
	# whose commit hash is no longer the one it landed.
	my $marker = landed_marker($path);
	my $wip = '';
	if (!length $head) {
		$wip = 'no commit to compare';
	}
	else {
		my $landed = ($marker && marker_landed($marker, $head)) ? 1 : 0;
		$landed = remote_landed($head, length $branch ? $branch : $head) unless $landed;
		$wip = length $branch ? "not merged into $trunk_ref"
			: "detached at a commit not on $trunk_ref" unless $landed;
	}
	if (length $wip) {
		say_line("wip     $path [$name] ($wip)");
		$kept++;
		next;
	}

	# Work that is not a commit still counts as WIP: a stash, or the checkpoint
	# an agent leaves while its task is open. Both live outside the tree git
	# status sees, so neither would stop a sweep on its own. A stash is shared
	# by every worktree (one refs/stash for the repo), so only entries whose
	# reflog subject names this worktree's branch count as its own; a stash made
	# on another branch must not freeze every landed tree.
	my $stash_branch = length $branch ? $branch : '(no branch)';
	my (undef, $stash) = git('stash', 'list', '--format=%gs');
	my $stash_mine = 0;
	for my $s (split /\n/, $stash // '') {
		if ($s =~ /^(?:WIP on|On) \Q$stash_branch\E:/) {
			$stash_mine = 1;
			last;
		}
	}
	if ($stash_mine) {
		say_line("wip     $path [$name] (a stash is waiting in this repo)");
		$kept++;
		next;
	}
	if (-e "$path/.shots/AGENT-CHECKPOINT.md") {
		say_line("wip     $path [$name] (an agent checkpoint is open)");
		$kept++;
		next;
	}

	my (undef, $dirty) = capture('git', '-C', $path, 'status', '--porcelain');
	if (length $dirty && !warden_conflict_residue($path, $dirty)) {
		say_line("wip     $path [$name] (uncommitted work)");
		$kept++;
		next;
	}

	if (in_use($path)) {
		say_line("wip     $path [$name] (a process is working in it)");
		$kept++;
		next;
	}

	# Activity is the newer of the directory and the last commit: an agent that
	# only edited files moves the directory, one that only committed moves %ct.
	# -M is in days and the commit age is in hours, so both are kept in hours.
	# This is a buffer someone asks for, not the default: the work is landed and
	# the tree is clean, so the only reason to wait is a person who wants the
	# directory to stand a little longer.
	if ($opt{'older-than'} > 0) {
		my $age_h = (-M $path) * 24;
		my ($crc, $ct) = capture('git', '-C', $path, 'log', '-1', '--format=%ct');
		if ($crc == 0 && (defined $ct) && $ct =~ /^\s*(\d+)/) {
			my $commit_age = (time - $1) / 3600;
			$age_h = $commit_age if !defined $age_h || $commit_age < $age_h;
		}
		# The landed stamp's own moment is the newest fact about the worktree:
		# a landing a minute ago must not be swept because its commit is old.
		my $lt = $marker ? $marker->{'landed_at'} : undef;
		if (defined $lt && $lt =~ /^\d+$/) {
			my $landed_age = (time - $lt) / 3600;
			$age_h = $landed_age if !defined $age_h || $landed_age < $age_h;
		}
		if (!defined $age_h || $age_h < $opt{'older-than'}) {
			say_line("idle    $path [$name] (younger than $opt{'older-than'} h)");
			$kept++;
			next;
		}
	}

	if (!$opt{'apply'}) {
		say_line("would   remove $path [$name]");
		$removed++;
		next;
	}

	my ($rrc, $rout) = git('worktree', 'remove', '--force', $path);
	if ($rrc != 0) {
		say_line("keep    $path [$name] (remove failed: $rout)");
		$kept++;
		next;
	}
	my $claim_ids = release_worktree_claim($path);
	say_line("        claim $claim_ids released") if length $claim_ids;
	if (length $branch) {
		my ($brc, $bout) = git('branch', '-D', $branch);
		say_line("        branch $branch not deleted: $bout") if $brc != 0;
		if ($opt{'remote'}) {
			my @push_args = ('push');
			# Deleting a ref ships no code, and the pre-push hook runs the
			# full suite on every push - minutes per branch, which stalls
			# this sweep. Only the agent/ and publish/ namespaces skip it;
			# any other branch keeps the hook's main/testing protection.
			push @push_args, '--no-verify' if $branch =~ m{^(?:agent|publish)/};
			push @push_args, 'origin', '--delete', $branch;
			my ($rrc, $rout) = capture('git', @push_args);
			say_line("        origin/$branch not deleted: $rout") if $rrc != 0;
		}
	}
	say_line("removed $path [$name]");
	$removed++;
}

if ($pruned) {
	git('worktree', 'prune');
	say_line("# pruned $pruned dead registration(s)");
}

# --- backup branches on origin --------------------------------------------
# agent_land backs a branch up to origin before it waits for the gate. After the
# landing the branch is redundant, and every one left behind is a "Compare & pull
# request" banner in GitHub. A publish/downloads-* branch is the same shape: a
# one-commit downloads.json bump per app release that lands on the trunk and
# then only the ref remains. Only the agent/ and publish/ namespaces are
# touched: any other remote branch may be someone's deliberate work.
if ($opt{'remote'}) {
	my ($rls, $heads) = capture('git', 'ls-remote', '--heads', 'origin', 'refs/heads/agent/*', 'refs/heads/publish/*');
	if ($rls != 0) {
		say_line('# could not list origin branches; skipped the remote sweep');
	}
	else {
		for my $line (split /\n/, $heads // '') {
			my ($sha, $ref) = split /\s+/, $line;
			next unless defined $ref && $ref =~ m{^refs/heads/((?:agent|publish)/.+)$};
			my $name = $1;
			if (!remote_landed($sha, "origin/$name")) {
				say_line("wip     origin/$name (its work is not on $trunk_ref)");
				$kept++;
				next;
			}
			if (!$opt{'apply'}) {
				say_line("would   remove origin/$name");
				$remotes++;
				next;
			}
			# Ref deletion only (see the worktree loop): no code ships, and
			# the full-suite pre-push hook would stall the sweep per branch.
			my ($drc, $dout) = capture('git', 'push', '--no-verify', 'origin', '--delete', $name);
			if ($drc != 0) {
				say_line("keep    origin/$name (delete failed: $dout)");
				next;
			}
			say_line("removed origin/$name");
			$remotes++;
		}
	}
}

# --- landed publish branches locally -------------------------------------
# A publish/downloads-* branch has no worktree, so the loop above never
# deletes its local ref: every app release leaves one behind here as well
# as on origin (the sweep above). Same landed proof, and never a branch
# checked out in a worktree.
if (!$opt{'remote-only'}) {
	my %checked_out;
	for my $w (@records) {
		my $b = $w->{'branch'} // '';
		$b =~ s{^refs/heads/}{};
		$checked_out{$b} = 1 if length $b;
	}
	my (undef, $pubs) = git('branch', '--list', 'publish/*', '--format=%(refname:short) %(objectname)');
	for my $line (split /\n/, $pubs // '') {
		my ($name, $sha) = split /\s+/, $line;
		next unless defined $name && defined $sha && $name =~ m{^publish/.+};
		if ($checked_out{$name}) {
			say_line("wip     $name (checked out in a worktree)");
			$kept++;
			next;
		}
		if (!remote_landed($sha, $name)) {
			say_line("wip     $name (its work is not on $trunk_ref)");
			$kept++;
			next;
		}
		if (!$opt{'apply'}) {
			say_line("would   remove $name");
			$locals++;
			next;
		}
		my ($drc, $dout) = git('branch', '-D', $name);
		if ($drc != 0) {
			say_line("keep    $name (delete failed: $dout)");
			next;
		}
		say_line("removed $name");
		$locals++;
	}
}

my $verb = $opt{'apply'} ? 'removed' : 'would remove';
say_line("# $verb $removed worktree(s), $remotes origin branch(es) and $locals local branch(es); kept $kept");
exit 0;

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
worktree_gc.pl - sweep agent worktrees whose work is landed and idle
  perl scripts/worktree_gc.pl [--apply] [--older-than HOURS] [--trunk main] [--no-fetch]
                              [--remote-only] [--no-remote]
  report only unless --apply; a worktree is safe only when its work is landed,
  its tree is clean, and nothing is open or waiting in it. A landed worktree is
  removed at the first sweep that sees it; --older-than HOURS asks for a buffer.
  The remote sweep deletes merged origin/agent/* and origin/publish/*
  branches (the lander's backups and the downloads publish refs), and a
  landed local publish/* ref goes with its origin twin.
USAGE
	exit $code;
}
