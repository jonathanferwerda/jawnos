#!/usr/bin/perl
# worktree_delta.pl - report what landed on the trunk since a worktree's base.
#
#   perl scripts/worktree_delta.pl
#   perl scripts/worktree_delta.pl lib/Foo.pm
#   perl scripts/worktree_delta.pl --worktree .worktrees/task lib/Foo.pm
#   perl scripts/worktree_delta.pl --trunk origin/working --diff lib/Foo.pm
#   perl scripts/worktree_delta.pl --json --file lib/Foo.pm
#
# The read-only companion to the warnings agent_write.pl / jawnos_write /
# jawnos_patch print. It resolves the worktree's trunk (origin/working, then
# origin/main, origin/testing, working, main, testing; or --trunk), the base
# (merge-base with HEAD), whether the branch tip's subject is already on the
# trunk (a landing preserves the subject past its rebase and v<version> -
# prefix), and the commits on the trunk that changed each named file since the
# base. With no PATH it lists every file changed on the trunk since the base
# and the trunk commits. --diff prints the unified diff; --json prints one
# object with the same data and the warning lines agent_write emits. Exit 0
# always unless the worktree or trunk cannot be read (2).

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

my %opt = (
	'worktree' => undef,
	'trunk'    => undef,
	'file'     => [],
	'diff'     => 0,
	'json'     => 0,
	'help'     => 0,
);
GetOptions(
	'worktree=s' => \$opt{'worktree'},
	'trunk=s'    => \$opt{'trunk'},
	'file=s@'    => \$opt{'file'},
	'diff'       => \$opt{'diff'},
	'json'       => \$opt{'json'},
	'help|h'     => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
worktree_delta.pl - what changed on the trunk since a worktree's base

  perl scripts/worktree_delta.pl [PATH ...] [--worktree DIR] [--trunk REF]
                                 [--file PATH] [--diff] [--json]

Reports the worktree, branch, HEAD, merge-base and trunk; whether the branch
tip's subject is already on the trunk (landed); and the commits on the trunk
that changed each PATH (or, with no PATH, every file changed and every trunk
commit) since the base. --diff prints git diff <base>..<trunk> for the paths.
--json prints one canonical JSON object, including the same warning lines
agent_write.pl emits. Exit 0 unless the worktree or trunk cannot be read (2).
USAGE
	exit $code;
}

sub fail {
	my ($msg) = @_;
	$msg =~ s/\n$//;
	print STDERR "worktree_delta: $msg\n";
	exit 2;
}

sub capture {
	my (@cmd) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, @cmd) };
	return (127, '', '') unless $pid;
	close $in;
	local $/;
	my $text = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $text, $e);
}

sub trim {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub git {
	my ($dir, @args) = @_;
	my ($code, $out, $err) = capture('git', '-C', $dir, @args);
	return ($code, trim($out), trim($err));
}

sub git_top {
	my ($dir) = @_;
	return '' unless defined $dir && length $dir && -d $dir;
	my ($code, $out) = git($dir, 'rev-parse', '--show-toplevel');
	return '' unless $code == 0 && length $out;
	my $real = abs_path($out);
	return defined $real && length $real ? $real : $out;
}

my $cwd = getcwd() // '.';
my $cwd_top = git_top($cwd);
my $workdir = $cwd;
if (defined $opt{'worktree'} && length $opt{'worktree'}) {
	my $w = $opt{'worktree'};
	my @tries = ($w =~ m{^/} ? ($w) : ("$cwd/$w", (length $cwd_top ? "$cwd_top/$w" : ())));
	my ($found) = grep { length && -d } @tries;
	fail("no such worktree: $w") unless defined $found && length $found;
	$workdir = abs_path($found) // $found;
}
my $root = git_top($workdir);
fail('not inside a git worktree') unless length $root;

my $trunk = '';
if (defined $opt{'trunk'} && length $opt{'trunk'}) {
	my ($code) = git($root, 'rev-parse', '--verify', '--quiet', $opt{'trunk'});
	fail("unknown trunk ref: $opt{'trunk'}") unless $code == 0;
	$trunk = $opt{'trunk'};
}
else {
	for my $ref (qw(origin/working origin/main origin/testing working main testing)) {
		my ($code) = git($root, 'rev-parse', '--verify', '--quiet', $ref);
		if ($code == 0) { $trunk = $ref; last; }
	}
}
fail('no trunk ref found (want origin/working, origin/main, working, main or --trunk)') unless length $trunk;

my ($head_code, $head) = git($root, 'rev-parse', '--verify', '--quiet', 'HEAD');
fail('worktree has no HEAD') unless $head_code == 0 && length $head;
my (undef, $branch) = git($root, 'rev-parse', '--abbrev-ref', 'HEAD');
$branch = '' if $branch eq 'HEAD';
my (undef, $subject) = git($root, 'log', '-1', '--format=%s', 'HEAD');
my ($mb_code, $mb) = git($root, 'merge-base', 'HEAD', $trunk);
fail("no merge base with $trunk") unless $mb_code == 0 && length $mb;
my $base_short = substr($mb, 0, 8);

my $strip_version = sub {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/^\s*v\d+\.\d+\.\d+\s+-\s+//;
	$s =~ s/\s+$//;
	return $s;
};
my $landed = 0;
my ($anc) = git($root, 'merge-base', '--is-ancestor', $head, $trunk);
if ($anc != 0) {
	my $want = $strip_version->($subject);
	if (length $want) {
		my (undef, $subjects) = git($root, 'log', $trunk, '--format=%s');
		for my $line (split /\n/, $subjects) {
			if ($strip_version->($line) eq $want) { $landed = 1; last; }
		}
	}
}

my @raw_paths = (@{ $opt{'file'} }, @ARGV);
my @paths;
for my $p (@raw_paths) {
	my $raw = defined $p ? "$p" : '';
	$raw =~ s/^\s+|\s+$//g;
	next unless length $raw;
	my $rel = $raw;
	if ($rel =~ m{^/}) {
		if (index($rel, "$root/") == 0) { $rel = substr($rel, length($root) + 1); }
		else { fail("path is outside the worktree: $raw"); }
	}
	$rel =~ s{^\./+}{};
	$rel =~ s{/+$}{};
	$rel =~ s{/+}{/}g;
	$rel =~ s{^\.worktrees/[^/]+/}{};
	fail("path is outside the worktree: $raw") if $rel =~ m{(?:^|/)\.\.(?:/|$)};
	fail("path is the worktree root: $raw") unless length $rel;
	push @paths, $rel;
}
my %seen_path;
@paths = grep { !$seen_path{$_}++ } @paths;

my (@files, @changed_files, @all_commits, @warnings);
if ($landed) {
	my $b = length $branch ? " [$branch]" : '';
	my $what = length $subject ? " (\"$subject\")" : '';
	push @warnings, "worktree$b is already landed on $trunk$what; its commit is on the trunk - writing here may duplicate landed work (perl scripts/worktree_gc.pl shows the sweep)";
}
for my $rel (@paths) {
	my ($code, $log) = git($root, 'log', '--format=%h%x09%s', "HEAD..$trunk", '--', $rel);
	my @rows = ($code == 0 && length $log) ? grep { length } split /\n/, $log : ();
	my @commits;
	for my $row (@rows) {
		my ($sha, $subj) = split /\t/, $row, 2;
		push @commits, { sha => defined $sha ? $sha : '', subject => defined $subj ? $subj : '' };
	}
	push @files, {
		path => $rel,
		changed => @commits ? JSON::PP::true() : JSON::PP::false(),
		commits => \@commits,
	};
	if (@commits) {
		my $count = scalar @commits;
		my $shown_n = $count > 5 ? 5 : $count;
		my $list = join('; ', map { "$_->{'sha'} $_->{'subject'}" } @commits[0 .. $shown_n - 1]);
		$list .= '; ... (+' . ($count - $shown_n) . ' more)' if $count > $shown_n;
		push @warnings,
			"$rel changed on $trunk in $count commit" . ($count == 1 ? '' : 's')
			. " since your worktree base (base $base_short): $list"
			. " - inspect with: git diff HEAD..$trunk -- $rel (git fetch origin first, then git rebase $trunk)";
	}
}
if (!@paths) {
	my ($ncode, $names) = git($root, 'diff', '--name-only', "$mb..$trunk");
	@changed_files = ($ncode == 0 && length $names) ? grep { length } split /\n/, $names : ();
	my ($lcode, $log) = git($root, 'log', '--format=%h%x09%s', "HEAD..$trunk");
	for my $row (($lcode == 0 && length $log) ? grep { length } split /\n/, $log : ()) {
		my ($sha, $subj) = split /\t/, $row, 2;
		push @all_commits, { sha => defined $sha ? $sha : '', subject => defined $subj ? $subj : '' };
	}
}

my $diff_text;
if ($opt{'diff'}) {
	my ($dcode, $dout);
	if (@paths) {
		($dcode, $dout) = capture('git', '-C', $root, 'diff', "$mb..$trunk", '--', @paths);
	}
	else {
		($dcode, $dout) = capture('git', '-C', $root, 'diff', "$mb..$trunk");
	}
	$diff_text = $dcode == 0 ? $dout : '';
}

if ($opt{'json'}) {
	print JSON::PP->new->utf8->canonical->encode({
		ok => JSON::PP::true(),
		worktree => $root,
		branch => $branch,
		head => $head,
		base => $mb,
		base_short => $base_short,
		trunk => $trunk,
		landed => $landed ? JSON::PP::true() : JSON::PP::false(),
		subject => $subject,
		files => \@files,
		changed_files => \@changed_files,
		commits => \@all_commits,
		warnings => \@warnings,
		(defined $diff_text ? (diff => $diff_text) : ()),
	}), "\n";
	exit 0;
}

my $b = length $branch ? " [$branch]" : '';
print "worktree $root$b head " . substr($head, 0, 8) . " base $base_short trunk $trunk\n";
print 'landed: ', ($landed ? "yes (\"$subject\" is already on $trunk)\n" : "no\n");
if (!@paths) {
	print 'changed on ', $trunk, ' since base ', $base_short, ' (', scalar(@changed_files), " file" . (@changed_files == 1 ? '' : 's'), "):\n";
	if (!@changed_files) { print "  none\n"; }
	else {
		my $shown = @changed_files > 50 ? 50 : scalar @changed_files;
		print "  $_\n" for @changed_files[0 .. $shown - 1];
		print '  ... (+' . (scalar(@changed_files) - $shown) . " more)\n" if @changed_files > $shown;
	}
	if (@all_commits) {
		print 'trunk commits since base (', scalar(@all_commits), "):\n";
		my $shown = @all_commits > 20 ? 20 : scalar @all_commits;
		print "  $_->{'sha'} $_->{'subject'}\n" for @all_commits[0 .. $shown - 1];
		print '  ... (+' . (scalar(@all_commits) - $shown) . " more)\n" if @all_commits > $shown;
	}
}
else {
	for my $f (@files) {
		my $rel = $f->{'path'};
		my @commits = @{ $f->{'commits'} || [] };
		if (!@commits) {
			print "clear: no trunk changes for $rel since base $base_short\n";
			next;
		}
		print "$rel: ", scalar(@commits), " commit" . (@commits == 1 ? '' : 's'),
			" on $trunk since base $base_short:\n";
		my $shown = @commits > 20 ? 20 : scalar @commits;
		print "  $_->{'sha'} $_->{'subject'}\n" for @commits[0 .. $shown - 1];
		print '  ... (+' . (scalar(@commits) - $shown) . " more)\n" if @commits > $shown;
	}
}
if ($opt{'diff'}) {
	print "\n", $diff_text if defined $diff_text && length $diff_text;
}
exit 0;
