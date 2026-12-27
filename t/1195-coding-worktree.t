#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Misc.pm perl/Coding.pl lib/JawnOS/Manager/Part29.pm t/100-coding-background.t t/103-coding-subagent.t t/1195-coding-worktree.t
# covers:    one coding conversation, one git worktree. The name is sanitised
#           before it becomes a path, the tree is added under .worktrees from
#           origin/working, an existing one is reused unchanged, and a failure
#           to create one is a clear error rather than a fall back to the
#           shared checkout.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Test::More;

require JawnOS::Domain::Coding;

# git is optional here: the name/path rules are pure and still run without it.
my $have_git = 0;
{
	local $/;
	if (open(my $g, '-|', 'git', '--version')) {
		$have_git = 1 if <$g>;
		close $g;
	}
}

sub must_run {
	system(@_) == 0 or die "command failed: @_\n";
}

sub capture {
	open(my $fh, '-|', @_) or return '';
	my $out = do { local $/; <$fh> };
	close $fh;
	$out = '' unless defined $out;
	$out =~ s/^\s+|\s+$//g;
	return $out;
}

# --- the name is sanitised before it is a path -------------------------------
is($subs::coding_conversation_slug->('ide'), 'ide', 'a plain name is unchanged');
is($subs::coding_conversation_slug->('fix the parser'), 'fixtheparser',
	'spaces are removed, the way the run record removes them');
is($subs::coding_conversation_slug->('../etc/passwd'), 'etcpasswd',
	'a traversal never reaches the path');
is($subs::coding_conversation_slug->('a.b_c-1'), 'ab_c-1', 'dots go, _ and - stay');
is($subs::coding_conversation_slug->('/!@#'), 'coding',
	'a name with nothing usable falls back to coding');
is($subs::coding_conversation_slug->(''), 'coding', 'an empty name falls back to coding');
is($subs::coding_conversation_slug->(undef), 'coding', 'an undef name falls back to coding');

# --- a real worktree from a ref ----------------------------------------------
SKIP: {
	skip 'git is not installed', 6 unless $have_git;

	my $tmp = tempdir(CLEANUP => 1);
	my $primary = "$tmp/jawnos";
	make_path($primary);

	must_run('git', '-C', $primary, 'init', '-q');
	must_run('git', '-C', $primary, 'symbolic-ref', 'HEAD', 'refs/heads/working');
	open(my $seed, '>', "$primary/seed.txt") or die "seed: $!";
	print $seed "seed\n";
	close $seed;
	must_run('git', '-C', $primary, 'add', '-A');
	must_run('git', '-C', $primary,
		'-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
		'commit', '-q', '-m', 'init');
	# The helper fetches origin/working best-effort; give it the ref locally so
	# the worktree can branch from it without a network.
	must_run('git', '-C', $primary, 'update-ref', 'refs/remotes/origin/working', 'HEAD');

	my $path;
	{
		no warnings 'redefine';
		local *subs::home = sub {
			my $p = $_[0];
			$p =~ s{^~}{$tmp};
			return $p;
		};
		$path = $subs::coding_conversation_repo->('demo');
	}
	is($path, "$tmp/jawnos/.worktrees/coding-demo",
		'a conversation runs under .worktrees/coding-<name>');
	ok(-e "$path/.git", 'the worktree was created');
	ok(-f "$path/.git", 'a linked worktree has a .git file, not a directory');
	ok(-f "$path/seed.txt", 'it is a checkout of origin/working');
	is(capture('git', '-C', $path, 'rev-parse', '--abbrev-ref', 'HEAD'),
		'agent/coding-demo', 'it is on its own agent/coding-<name> branch');

	{
		no warnings 'redefine';
		local *subs::home = sub {
			my $p = $_[0];
			$p =~ s{^~}{$tmp};
			return $p;
		};
		is($subs::coding_conversation_repo->('demo'), $path,
			'an existing worktree is reused as-is, not replaced');
	}
}

# --- a failure never falls back to the shared checkout -----------------------
SKIP: {
	skip 'git is not installed', 2 unless $have_git;

	my $tmp = tempdir(CLEANUP => 1);
	my $primary = "$tmp/jawnos";
	make_path($primary);
	must_run('git', '-C', $primary, 'init', '-q');
	# A commit, but no origin/working: the fetch has nothing to give, and the
	# branch point the run needs does not exist.
	must_run('git', '-C', $primary, 'symbolic-ref', 'HEAD', 'refs/heads/main');
	open(my $seed, '>', "$primary/seed.txt") or die "seed: $!";
	print $seed "seed\n";
	close $seed;
	must_run('git', '-C', $primary, 'add', '-A');
	must_run('git', '-C', $primary,
		'-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
		'commit', '-q', '-m', 'init');

	my $died = '';
	{
		no warnings 'redefine';
		local *subs::home = sub {
			my $p = $_[0];
			$p =~ s{^~}{$tmp};
			return $p;
		};
		eval { $subs::coding_conversation_repo->('doomed'); 1 };
		$died = $@ // '';
	}
	like($died, qr/could not create the worktree/,
		'a worktree that cannot be created is a clear error');
	like($died, qr/origin\/working|not a valid|fatal/i,
		'and it names why, instead of silently using the shared checkout');
}

# --- the running line tally beside the run number ---------------------------
SKIP: {
	skip 'git is not installed', 6 unless $have_git;

	my $dir = tempdir(CLEANUP => 1);
	must_run('git', '-C', $dir, 'init', '-q');
	must_run('git', '-C', $dir, 'symbolic-ref', 'HEAD', 'refs/heads/working');
	open(my $seed, '>', "$dir/a.txt") or die "a: $!";
	print $seed "one\ntwo\nthree\n";
	close $seed;
	must_run('git', '-C', $dir, 'add', 'a.txt');
	must_run('git', '-C', $dir, '-c', 'user.name=Test', '-c', 'user.email=email_test',
		'commit', '-q', '-m', 'seed');
	open($seed, '>', "$dir/a.txt") or die "a: $!";
	print $seed "one\nTWO\nthree\nfour\n";
	close $seed;
	open($seed, '>', "$dir/b.txt") or die "b: $!";
	print $seed "x\ny\n";
	close $seed;
	local $subs::coding_diff_tally_ttl = 0;
	my $tally = subs::coding_diff_tally($dir);
	is($tally->{'added'}, 4, 'the two added lines and the two-line new file count as added');
	is($tally->{'removed'}, 1, 'the replaced line counts as removed');
	is($tally->{'files'}, 2, 'both files are counted');
	is(subs::coding_diff_tally("$dir/missing")->{'added'}, 0, 'a missing directory is the zero tally');
}

done_testing();
