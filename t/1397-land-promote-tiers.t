# tests-for: scripts/land_promote.pl scripts/land_lib.pl scripts/systemd/jawnos-land-testing.service scripts/systemd/jawnos-land-testing.timer scripts/systemd/jawnos-land-promote.service scripts/systemd/jawnos-land-promote.timer
# suite: slots 1
# covers:    the working -> testing -> main chain: a candidate promotion moves
#           testing without applying to the primary, records the candidate tip
#           under testing's name, and the release promotion trusts that record
#           after a working wave overwrites the single global slot; both steps
#           run while a wave holds the land lock and the other destination holds
#           its promotion lock, a mid-suite source move does not reach the
#           destination, and a hand-moved candidate is gated

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Fcntl qw(:flock);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Test::More;

my $real = abs_path("$FindBin::Bin/..");
my $have_git = `git --version 2>/dev/null`;
plan skip_all => 'git is not installed' unless $have_git;

my $tmp     = tempdir(CLEANUP => 1);
my $origin  = "$tmp/origin.git";
my $seed    = "$tmp/seed";
my $primary = "$tmp/primary";
my $qa      = "$tmp/qa";
my $marker  = "$tmp/suite-ran";
# A shell command the fake suite runs mid-flight, so a test can move the source
# branch while the promoter is testing its snapshot.
our $ADVANCE = '';

sub run {
	my ($cwd, @args) = @_;
	system('git', '-C', $cwd, @args) == 0
		or die "git -C $cwd @args failed\n";
}

sub capture {
	my ($cwd, @args) = @_;
	my $out = `git -C "$cwd" @args 2>&1`;
	chomp $out;
	return $out;
}

# Run the real promoter against the fixture with the fixture as cwd. The script
# lives in the worktree, so FindBin finds the real land_lib.pl and test_budget.pl;
# every git operation follows LandQueue::repo() from the cwd.
sub run_promote {
	my (@args) = @_;
	my $old = getcwd();
	chdir($primary) or die "chdir primary: $!";
	local $ENV{'JAWNOS_QA_ROOT'} = $qa;
	local $ENV{'JAWNOS_TEST_SLOTS_DIR'} = "$tmp/slots";
	local $ENV{'HOME'} = $tmp;
	local $ENV{'LAND_TEST_ADVANCE'} = $ADVANCE;
	my ($wtr, $rdr);
	# The same handle for the child's stdout and stderr merges the two, so one
	# read cannot deadlock on a pipe the other side is waiting to drain.
	my $pid = open3($wtr, $rdr, $rdr, $^X, "$real/scripts/land_promote.pl", @args);
	close $wtr;
	my $out = do { local $/; <$rdr> } // '';
	waitpid($pid, 0);
	my $rc = $? >> 8;
	chdir($old) or die "chdir back: $!";
	return ($rc, $out);
}

# A promotion must never take the coordinator's land lock. Hold it the way a
# wave does and prove the promotion still moves its destination; --lock-wait 1
# makes a mistaken lock fail fast instead of hanging the test.
sub with_land_lock {
	my ($code) = @_;
	open(my $fh, '>>', "$primary/.git/jawnos-land.lock") or die "open land lock: $!";
	flock($fh, LOCK_EX | LOCK_NB) or die 'cannot hold the land lock';
	my @out = $code->();
	flock($fh, LOCK_UN);
	close $fh;
	return wantarray ? @out : $out[0];
}

# Promotions lock per destination: the testing candidate and the main release
# run together, and only two promotions of the same branch wait for each other.
# Hold the other destination's lock and prove the promotion still proceeds.
sub with_promote_lock {
	my ($dest, $code) = @_;
	open(my $fh, '>>', "$primary/.git/jawnos-promote-$dest.lock") or die "open promote lock: $!";
	flock($fh, LOCK_EX | LOCK_NB) or die "cannot hold the $dest promotion lock";
	my @out = $code->();
	flock($fh, LOCK_UN);
	close $fh;
	return wantarray ? @out : $out[0];
}

run($tmp, 'init', '--bare', '-q', '--initial-branch=main', $origin);
run($tmp, 'clone', '-q', $origin, $seed);
run($seed, 'config', 'user.email', 'test@jawnos.invalid');
run($seed, 'config', 'user.name', 'JawnOS test');

write_file("$seed/VERSION", "0.1.1\n");
write_file("$seed/code.txt", "one\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.1 - one');
run($seed, 'push', '-q', 'origin', 'main');

# The working branch carries a fake suite so the test can prove the trusted
# promotions do not run it and a hand-moved candidate does.
make_path("$seed/scripts");
write_file("$seed/scripts/run_tests.pl", <<"PL");
#!/usr/bin/perl
open(my \$fh, '>>', '$marker') or die \$!;
print \$fh "ran\\n";
close \$fh;
if (my \$advance = \$ENV{'LAND_TEST_ADVANCE'}) {
	system(\$advance);
}
exit 0;
PL
chmod 0755, "$seed/scripts/run_tests.pl";
run($seed, 'checkout', '-q', '-b', 'working', 'main');
write_file("$seed/VERSION", "0.1.2\n");
write_file("$seed/code.txt", "two\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.2 - two');
run($seed, 'push', '-q', 'origin', 'working');
run($seed, 'checkout', '-q', 'main');

# No origin/testing yet: the first candidate run must create it at main.
run($tmp, 'clone', '-q', $origin, $primary);
run($primary, 'config', 'user.email', 'test@jawnos.invalid');
run($primary, 'config', 'user.name', 'JawnOS test');

my $working_sha = capture($primary, 'rev-parse', 'origin/working');
my $main_sha = capture($primary, 'rev-parse', 'origin/main');
make_path("$primary/.git/land-queue");
write_file("$primary/.git/land-queue/tested.json", JSON::PP->new->encode({
	sha => $working_sha, at => time, scope => 'release', nightly => 1, release => 1,
}));

# --- the candidate promotion -------------------------------------------------
my ($rc, $out) = with_land_lock(sub {
	return with_promote_lock('main', sub {
		return run_promote('--once', '--trunk', 'working', '--main', 'testing',
			'--no-apply', '--no-restart', '--lock-wait', '1');
	});
});
is($rc, 0, 'the candidate exits 0 while a wave holds the land lock and main holds the release lock')
	or diag($out);
run($primary, 'fetch', '-q', 'origin');
is(capture($primary, 'rev-parse', 'origin/testing'), $working_sha,
	'testing moved to the working tip');
is(capture($primary, 'rev-parse', 'HEAD'), $main_sha,
	'--no-apply leaves the primary on main');
ok(!-e $marker, 'a recorded tip does not re-run the suite');
is(read_file("$primary/code.txt"), "one\n", 'the primary tree still carries main, not the candidate');

my $candidate_record = eval { JSON::PP->new->decode(read_file("$primary/.git/land-queue/tested-testing.json")) };
ok(ref $candidate_record eq 'HASH', 'the candidate wrote a record named for testing');
is($candidate_record->{'sha'} // '', $working_sha, 'and it names the candidate tip');

# --- the release promotion ---------------------------------------------------
# A working wave overwrites the single global slot after the candidate moved.
# The release must still find testing's own record and skip the suite.
write_file("$primary/.git/land-queue/tested.json", JSON::PP->new->encode({
	sha => '0' x 40, at => time, scope => 'paths', nightly => 0,
}));
my ($rrc, $rout) = with_land_lock(sub {
	return with_promote_lock('testing', sub {
		return run_promote('--once', '--trunk', 'testing', '--main', 'main', '--no-restart', '--lock-wait', '1');
	});
});
is($rrc, 0, 'the release exits 0 while a wave holds the land lock and testing holds the candidate lock')
	or diag($rout);
run($primary, 'fetch', '-q', 'origin');
is(capture($primary, 'rev-parse', 'origin/main'), $working_sha,
	'main moved to the tested candidate');
is(capture($primary, 'rev-parse', 'HEAD'), $working_sha,
	'the primary fast-forwarded to main');
ok(!-e $marker, 'the release trusts testing\'s record after the global slot changed');
is(read_file("$primary/code.txt"), "two\n", 'the primary carries the candidate tree');

# --- a hand-moved candidate is not trusted -----------------------------------
# Move testing by hand (no matching record) and prove the release runs the
# suite instead of promoting an untested tip.
run($seed, 'fetch', '-q', 'origin');
run($seed, 'checkout', '-q', '-B', 'testing', 'origin/testing');
write_file("$seed/code.txt", "three\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.3 - hand moved');
run($seed, 'push', '-q', 'origin', 'testing');
my $hand_sha = capture($seed, 'rev-parse', 'testing');
# Move testing again while the release suite runs. The release pinned the tip
# before the suite; main must receive that snapshot, not the newer commit.
$ADVANCE = "cd $seed && git fetch -q origin && git checkout -q -B testing origin/testing"
	. " && echo race >> race.txt && git add race.txt"
	. " && git commit -qm 'race: testing moved' && git push -q origin testing";
my ($hrc, $hout) = with_land_lock(sub {
	return with_promote_lock('testing', sub {
		return run_promote('--once', '--trunk', 'testing', '--main', 'main', '--no-restart', '--lock-wait', '1');
	});
});
$ADVANCE = '';
is($hrc, 0, 'the release of a hand-moved candidate exits 0') or diag($hout);
run($primary, 'fetch', '-q', 'origin');
ok(-e $marker, 'an untrusted candidate runs the suite');
my $race_sha = capture($primary, 'rev-parse', 'origin/testing');
isnt($race_sha, $hand_sha, 'testing moved while the release suite ran');
is(capture($primary, 'rev-parse', 'origin/main'), $hand_sha,
	'only a green suite moves main, and it is the tested snapshot');
is(read_file("$primary/code.txt"), "three\n", 'the primary carries the hand-moved tree');
ok(!-e "$primary/race.txt", 'the race commit stayed off main');
`git -C "$primary" cat-file -e origin/main:race.txt 2>&1`;
isnt($? >> 8, 0, 'main does not hold the untested race tree');

done_testing();
