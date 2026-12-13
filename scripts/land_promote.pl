#!/usr/bin/perl

# Promote one tested branch to another.
#
#   perl scripts/land_promote.pl --once
#   perl scripts/land_promote.pl --once --dry-run
#   perl scripts/land_promote.pl --once --jobs 6
#
# --jobs defaults to the box's lander budget (see scripts/test_budget.pl).
# The shipped units pass --jobs 2 --nice 10, so a candidate or release suite
# yields to the coordinator's wave; a manual run keeps the full budget and the
# caller's priority unless it passes them.
#
# The shipped chain is working -> testing -> main:
#
#   perl scripts/land_promote.pl --once --trunk working --main testing \
#        --no-apply --no-restart
#   perl scripts/land_promote.pl --once --trunk testing --main main
#
# --trunk is the source branch and --main is the destination (--from/--to are
# aliases). A candidate promotion (destination is not main) passes --no-apply:
# it moves the candidate branch and leaves the primary checkout on main, so a
# candidate never becomes the running app. --no-restart is redundant with
# --no-apply but the unit passes it explicitly.
#
# working is the coordinator's trunk: agents land their tickets there, tested.
# testing is the release candidate: the newest working tip after the release
# gate. main is the stable branch the app runs. This job takes a per-destination
# promotion lock (so two promotions of the same branch never overlap, while the
# daily candidate and the weekly release run together), rebases nothing, and only
# then fast-forwards the destination to the pinned source tip and (unless
# --no-apply) restarts the primary checkout. The promotion lock is separate from
# the land lock, so a promotion never blocks the landing queue; a wave can keep
# landing on working while the suite runs or the release is applied. The
# coordinator
# records the tip and the scope of the suite it
# passed; a record is trusted only when it says the tip passed the FULL suite
# AND the nightly hardware gates. A working wave is non-nightly by design, a
# scoped wave and a hand push are not full, so the candidate promotion normally
# runs the release suite itself and records the tip under the candidate branch's
# name. The release promotion reads that record and is a pure fast-forward; a
# candidate moved by hand falls back to running the suite.
# That release suite is the picker's release tier over the files changed
# since main (audits and claimed nightly tests included; a t/lib change, no
# picker or an older picker falls back to the full nightly suite), under the
# gate lease and with one targeted retry of the failed files - the full
# 1,200-test run took ~10 minutes under load and lost whole promotions to
# one timing flake. A passing release suite is recorded, so a promote that
# then fails to push does not re-run it for the same tip. If the destination is
# not an ancestor of the source, or the suite is red, nothing moves; the event
# log says why.
#
# It bootstraps a missing source from the destination (working from main), and a
# missing middle tier from main (testing on its first run). Both tips are pinned
# by SHA when the run starts, so a wave that lands while the suite runs cannot
# change what the destination receives; the next run picks up the newer tip. One
# promotion at a time; a held promotion lock is a later look, not a failure.

use strict;
use warnings;

use Fcntl qw(:flock);
use File::Path qw(make_path rmtree);
use File::Slurp qw(write_file);
use FindBin;
use Getopt::Long qw(GetOptions);
use POSIX qw(strftime);

require "$FindBin::Bin/land_lib.pl";

# The promoter runs under systemd, whose PATH omits the user's cargo bin. The
# release gate now includes the `# suite: nightly` Rust tests, so put cargo on
# PATH before the suite asks for it (the same rule qa/run.pl follows).
my $cargo_bin = (($ENV{'HOME'} || '') . '/.cargo/bin');
if ($cargo_bin =~ m{/} && -d $cargo_bin) {
	$ENV{'PATH'} = $ENV{'PATH'} ? "$cargo_bin:$ENV{'PATH'}" : $cargo_bin;
}

my %opt = (
	'trunk'   => 'working',
	'main'    => 'main',
	'jobs'    => LandQueue::suite_jobs(),
	'nice'    => 0,
	'timeout'   => 1800,
	'lock_wait' => 180,
	'restart'   => 1,
	'apply'     => 1,
	'once'    => 0,
	'dry_run' => 0,
);
GetOptions(
	'trunk|from=s' => \$opt{'trunk'},
	'main|to=s'    => \$opt{'main'},
	'jobs=s'      => \$opt{'jobs'},
	'nice=s'      => \$opt{'nice'},
	'timeout=s'   => \$opt{'timeout'},
	'lock-wait=s' => \$opt{'lock_wait'},
	'no-restart'  => sub { $opt{'restart'} = 0 },
	'no-apply'    => sub { $opt{'apply'} = 0 },
	'once'        => \$opt{'once'},
	'dry-run'     => \$opt{'dry_run'},
	'help'        => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) unless $opt{'jobs'} =~ /^\d+$/ && $opt{'jobs'} >= 1 && $opt{'jobs'} <= 8;
usage(2) unless $opt{'nice'} =~ /^\d+$/ && $opt{'nice'} <= 19;
usage(2) unless $opt{'timeout'} =~ /^\d+$/ && $opt{'timeout'} > 0;
usage(2) unless $opt{'lock_wait'} =~ /^\d+$/;
usage(2) unless $opt{'trunk'} =~ /\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/;
usage(2) unless $opt{'main'}  =~ /\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/;
usage(2) if $opt{'trunk'} eq $opt{'main'};

my ($root, $common) = eval { LandQueue::repo() };
if (!$root) {
	my $why = $@ || 'not inside a git worktree';
	$why =~ s/\s+$//;
	print STDERR "land_promote: $why\n";
	exit 2;
}
my $primary = LandQueue::primary_checkout($root);
my $dir = LandQueue::queue_dir($common);
my $qa_root = ($ENV{'JAWNOS_QA_ROOT'} || (($ENV{'HOME'} || '.') . '/jawnos-qa'));
$qa_root =~ s{/+$}{};
my $promote_root = "$qa_root/promote";

# Two promotions of the same destination must not overlap, but testing and main
# move different branches from pinned sources, so they can run at the same time:
# the weekly release and the daily candidate never hold each other up. A
# promotion must also never stop the landing queue, so this lock is not the
# coordinator's land lock.
my $promote_key = $opt{'main'};
$promote_key =~ s/[^A-Za-z0-9_.-]+/_/g;
$promote_key =~ s/^[._]+//;
$promote_key = 'main' unless length $promote_key;
my $promote_lock;
if (!$opt{'dry_run'}) {
	$promote_lock = acquire_lock("$common/jawnos-promote-$promote_key.lock",
		"$opt{'main'} promotion");
}

my ($frc, $fout) = git_in($primary, 'fetch', 'origin', '--quiet');
if ($frc != 0) {
	print STDERR "land_promote: fetch failed: $fout\n";
	exit 0;
}

my $working = "origin/$opt{'trunk'}";
my $main = "origin/$opt{'main'}";
# A middle tier starts at main, the common released ancestor. The original
# bootstrap below covers a missing source (working from main); this covers the
# other side, testing on its first working->testing run. Creating it at main
# means the first run sees the whole candidate delta and gates it, rather than
# silently creating testing at the working tip and waiting for a wave.
if (!ref_exists($main) && $opt{'main'} ne 'main') {
	if ($opt{'dry_run'}) {
		print "land_promote: would create $main from origin/main\n";
		exit 0;
	}
	my ($crc, $cout) = push_tested($primary, "origin/main:refs/heads/$opt{'main'}");
	if ($crc != 0) {
		print STDERR "land_promote: could not create $main from origin/main: $cout\n";
		event('create_failed', working => '', main => '');
		exit 0;
	}
	git_in($primary, 'fetch', 'origin', '--quiet');
	if (!ref_exists($main)) {
		print STDERR "land_promote: $main still does not exist after the create\n";
		event('create_failed', working => '', main => '');
		exit 0;
	}
}
if (!ref_exists($working)) {
	if ($opt{'dry_run'}) {
		print "land_promote: would create $working from $main\n";
		exit 0;
	}
	my ($crc, $cout) = push_tested($primary, "$main:refs/heads/$opt{'trunk'}");
	if ($crc != 0) {
		print STDERR "land_promote: could not create $working from $main: $cout\n";
		event('create_failed', working => '', main => '');
		exit 0;
	}
	git_in($primary, 'fetch', 'origin', '--quiet');
	if (!ref_exists($working)) {
		print STDERR "land_promote: $working still does not exist after the create\n";
		event('create_failed', working => '', main => '');
		exit 0;
	}
}

# Pin both tips before anything tests or moves. The suite can outlive a landing
# wave; a ref that moves under it would make the destination receive a tip this
# run never tested. Every decision and the push below use these SHAs, not the
# moving refs, so the candidate and the release are always the tree the suite
# actually ran on.
my $working_sha = ref_sha($working);
my $main_sha = ref_sha($main);
if (!length $working_sha || !length $main_sha) {
	print STDERR "land_promote: cannot resolve $working or $main\n";
	event('missing', working => $working_sha, main => $main_sha);
	exit 0;
}

my ($arc) = git_in($primary, 'merge-base', '--is-ancestor', $main_sha, $working_sha);
if ($arc != 0) {
	print STDERR "land_promote: $main is not an ancestor of $working; reconcile by hand\n";
	event('diverged', working => $working_sha, main => $main_sha);
	exit 0;
}

my (undef, $ahead) = git_in($primary, 'rev-list', '--count', "$main_sha..$working_sha");
if (($ahead // '') eq '0') {
	print "land_promote: $working has nothing new for $main\n";
	event('nothing', working => $working_sha, main => $main_sha);
	exit 0;
}

# The PID keeps concurrent promotions (testing and main) out of each other's
# worktree and log even when both start in the same second.
my $stamp = strftime('%Y%m%d-%H%M%S', localtime) . "-$$";
my $wt = "$promote_root/$stamp";
my $log = "$qa_root/promote-$stamp.log";

# The coordinator records the tip and the scope of the suite it passed before it
# pushes. Only a tip it tested with the FULL suite is promoted without another
# run: a scoped working gate is the fast gate, so a candidate or a release
# always runs everything. A hand push (no record) is the same.
#
# The candidate promotion writes its record under the candidate branch's name
# (tested-testing.json) as well as the global slot, because every wave
# overwrites the slot. The release promotion reads the source branch's record
# first and only then the slot, so a working wave after the candidate promotion
# cannot erase the evidence the release trusts.
my $tested = LandQueue::tested_read($dir, $opt{'trunk'});
if (!$tested || ($tested->{'sha'} // '') ne $working_sha) {
	my $global = LandQueue::tested_read($dir);
	$tested = $global if $global && ($global->{'sha'} // '') eq $working_sha;
}
my $recorded = ($tested && ($tested->{'sha'} // '') eq $working_sha) ? 1 : 0;
my $trusted = ($recorded
	&& (($tested->{'scope'} // '') eq 'full' || ($tested->{'scope'} // '') eq 'release')
	&& ($tested->{'nightly'} // 0)) ? 1 : 0;

if ($opt{'dry_run'}) {
	print "land_promote: would " . ($trusted ? 'fast-forward' : 'test')
		. " $working ($ahead commit(s)) and fast-forward $main\n";
	exit 0;
}

my $worktree_made = 0;
if ($trusted) {
	print "land_promote: $working is the tip tested with the "
		. (($tested->{'scope'} // '') eq 'release' ? 'release' : 'full nightly')
		. " suite; the suite is not repeated\n";
	# The evidence may have come from the global slot for the source; pin it
	# under the destination as well, so a later wave cannot erase it before the
	# next promotion in the chain reads it.
	if ($opt{'main'} ne 'main') {
		LandQueue::tested_write($dir, $working_sha,
			trunk => $opt{'trunk'}, size => ($tested->{'size'} // 0),
			scope => ($tested->{'scope'} // 'release'), nightly => 1, release => 1,
			branch => $opt{'main'});
	}
}
else {
	make_path($promote_root) unless -d $promote_root;
	my ($wrc, $wout) = git_in($primary, 'worktree', 'add', '--detach', $wt, $working_sha);
	if ($wrc != 0) {
		print STDERR "land_promote: could not create the promotion worktree: $wout\n";
		event('worktree_failed', working => $working_sha, main => $main_sha);
		exit 0;
	}
	$worktree_made = 1;

	# The release tier over everything changed since main: the audits and
	# the nightly tests the delta claims run here, the wave-scoped feature
	# tests re-run on the integrated tip, and a t/lib change or an older
	# picker falls back to the full nightly suite below.
	# The delta is between the origin refs the promotion is deciding on,
	# never the primary's local branches (its local main follows working
	# through the code sync and would shrink the delta to nothing).
	my @delta = LandQueue::changed_files($primary, $main_sha, $working_sha);
	my ($scope, $tests) = LandQueue::suite_scope_for($wt, \@delta, 'release');
	my @suite_args = $scope eq 'paths' ? @$tests : ();
	print "land_promote: $working was not fully tested; the release gate runs "
		. ($scope eq 'paths' ? 'the scoped suite for ' . scalar(@suite_args) . ' test(s) changed since main'
			: $scope eq 'none' ? 'nothing (no test observes the delta)'
			: 'the full suite')
		. "\n";

	my $src = 0;
	my $sout = '';
	if ($scope ne 'none') {
		# The promoter gated main; ask for the runner's reserved land role and leave
		# the children at the caller's priority, under the gate lease so
		# iterating suites yield while the release gate runs.
		local $ENV{'JAWNOS_TEST_ROLE'} = 'land';
		my @role = LandQueue::suite_role_args("$wt/scripts/run_tests.pl");
		my @nightly = $scope eq 'full' ? ('--nightly') : ();
		eval { TestBudget::gate_write($opt{'jobs'}) };
		($src, $sout) = LandQueue::run_in($wt,
			'timeout', $opt{'timeout'}, $^X, "$wt/scripts/run_tests.pl",
			'--jobs', $opt{'jobs'}, '--nice', $opt{'nice'}, @role, @nightly, @suite_args);
		if ($src != 0) {
			# One targeted retry of the named failures, as the coordinator
			# does: a load flake (the Dec 8 cargo timing failure) must not
			# cost a whole promotion, nor a second full suite.
			my @failed = LandQueue::suite_failed_tests($sout);
			if (@failed) {
				print STDERR "land_promote: retrying only " . scalar(@failed) . " failed test(s)\n";
				my ($rsrc, $rsout) = LandQueue::run_in($wt,
					'timeout', $opt{'timeout'}, $^X, "$wt/scripts/run_tests.pl",
					'--jobs', $opt{'jobs'}, '--nice', $opt{'nice'}, @role, @nightly, @failed);
				if ($rsrc == 0) {
					$src = 0;
					$sout .= "\nland_promote: the targeted retry passed (load)\n";
				}
				else {
					$sout = $rsout;
				}
			}
		}
		TestBudget::gate_clear();
	}
	write_file($log, $sout);
	if ($src != 0) {
		git_in($primary, 'worktree', 'remove', '--force', $wt);
		print STDERR "land_promote: the suite is red on $working; nothing moved (exit $src, log $log)\n";
		event('red', working => $working_sha, main => $main_sha, suite_exit => $src, log => $log);
		exit 0;
	}
	# Record the pass for this exact tip: if the push below is refused, the
	# next promoter run trusts the record instead of re-running the suite. A
	# candidate also gets its own named record for the next step in the chain.
	LandQueue::tested_write($dir, $working_sha,
		trunk => $opt{'trunk'}, size => scalar(@delta),
		scope => ($scope eq 'full' ? 'full' : 'release'), nightly => 1, release => 1,
		($opt{'main'} ne 'main' ? (branch => $opt{'main'}) : ()));
}

my $version_at = $worktree_made ? $wt : $primary;
my $version_ref = $worktree_made ? 'HEAD' : $working_sha;
my (undef, $version) = git_in($version_at, 'show', "$version_ref:VERSION");
$version = '' unless defined $version;
$version =~ s/\s+//g;
my (undef, $subject) = git_in($version_at, 'log', '-1', '--format=%s', $version_ref);
$subject = '' unless defined $subject;
$subject =~ s/^\s*v?\d+\.\d+\.\d+\s*-\s*//;
$subject =~ s/\s+$//;

# The suite ran on a pinned snapshot, so the landing queue was free to keep
# landing. The push moves the destination only; it needs no land lock, and a
# promotion must never hold up a wave on working.
my ($prc, $pout) = push_tested($primary, "$working_sha:refs/heads/$opt{'main'}");
if ($prc != 0) {
	git_in($primary, 'worktree', 'remove', '--force', $wt) if $worktree_made;
	print STDERR "land_promote: the $opt{'main'} push was refused: $pout\n";
	event('push_rejected', from => $opt{'trunk'}, to => $opt{'main'},
		working => $working_sha, main => $main_sha, version => $version);
	release_lock($promote_lock);
	exit 0;
}

# A candidate promotion leaves the primary checkout on main: --no-apply is what
# keeps the soak branch off the running app. --no-restart alone is not enough,
# because apply_primary would still fast-forward the primary to the candidate.
my ($applied, $apply_why, $restart) = (1, '', 'skipped');
if ($opt{'apply'}) {
	($applied, $apply_why, $restart) = apply_primary($primary, $opt{'main'}, $opt{'restart'} ? $version : '', $subject);
}
if (!$applied) {
	print STDERR "land_promote: promoted $working_sha, but the primary checkout did not take it: $apply_why\n";
}
elsif ($restart eq 'failed') {
	print STDERR "land_promote: promoted $working_sha, but the restart failed\n";
}
else {
	print "land_promote: promoted $opt{'main'} to $working_sha" . (length $version ? " (v$version)" : '') . "\n";
}
event('promoted',
	from => $opt{'trunk'}, to => $opt{'main'},
	working => $working_sha, main => $main_sha, version => $version,
	suite => $trusted ? 'recorded' : 'ran',
	apply => $opt{'apply'} ? ($applied ? 'ok' : 'blocked') : 'skipped', restart => $restart,
);
git_in($primary, 'worktree', 'remove', '--force', $wt) if $worktree_made;
release_lock($promote_lock);
exit 0;

# The pre-push hook is the gate for a hand push. This job already ran the suite
# on the tree it is promoting (or, for the bootstrap, pushes the tip of main,
# which the queue tested), so tell the hook not to run it a second time: a
# flaky repeat would block a green promotion. The coordinator and agent_land
# mark their pushes the same way.
sub push_tested {
	my ($cwd, $spec) = @_;
	local $ENV{'JAWNOS_SUITE_ALREADY_RUN'} = 1;
	# The pre-push hook lets only the promoter (and agent_land.pl, the owner's
	# hand-land) move main; name ourselves so it does not refuse the release.
	local $ENV{'JAWNOS_LAND_PROMOTE'} = 1;
	return git_in($cwd, 'push', 'origin', $spec);
}

sub apply_primary {
	my ($primary, $main, $version, $subject) = @_;
	my ($frc, $fout) = git_in($primary, 'fetch', 'origin', '--quiet');
	return (0, "fetch failed: $fout", 'skipped') if $frc != 0;
	# Untracked files count too, and the flag is explicit so a user's
	# status.showUntrackedFiles=no cannot hide them: a stray file at the root is
	# how a one-off loop in the checkout goes unnoticed until it is committed.
	# Ignored files (.shots/, releases/, the live database) stay out of it.
	my (undef, $dirty) = git_in($primary, 'status', '--porcelain', '--untracked-files=normal');
	return (0, "the primary checkout has uncommitted or untracked files; commit or remove them:\n$dirty", 'skipped')
		if length $dirty;
	my ($mrc, $mout) = git_in($primary, 'merge', '--ff-only', "origin/$main");
	return (0, "fast-forward failed: $mout", 'skipped') if $mrc != 0;
	return (1, '', 'skipped') unless $opt{'restart'};
	my $script = "$primary/scripts/restart.pl";
	return (1, '', 'skipped') unless -f $script;
	my $reason = 'promotion' . (length $version ? " v$version" : '') . (length $subject ? " - $subject" : '');
	my ($rrc, $rout) = LandQueue::run_cmd($^X, $script, '--reason', $reason);
	return (1, '', $rrc == 0 ? 'ok' : 'failed');
}

sub event {
	my ($result, %a) = @_;
	LandQueue::event($dir, { event => 'promotion', result => $result, %a });
}

sub ref_exists {
	my ($ref) = @_;
	my ($rc) = git_in($primary, 'rev-parse', '--verify', '--quiet', $ref);
	return $rc == 0;
}

sub ref_sha {
	my ($ref) = @_;
	my (undef, $sha) = git_in($primary, 'rev-parse', '--verify', $ref);
	$sha =~ s/\s+//g;
	return $sha;
}

sub git_in {
	my ($cwd, @cmd) = @_;
	return LandQueue::run_in($cwd, 'git', @cmd);
}

# A blocking per-destination promotion lock with a deadline. It keeps two
# promotions of the same branch apart; it is not the land lock, so a promotion
# never blocks a wave on working. --lock-wait 0 is the old instant refusal.
sub acquire_lock {
	my ($path, $label) = @_;
	open(my $fh, '>>', $path) or do {
		print STDERR "land_promote: cannot open the $label lock: $!\n";
		exit 2;
	};
	$fh->autoflush(1);
	my $deadline = time + $opt{'lock_wait'};
	while (!flock($fh, LOCK_EX | LOCK_NB)) {
		if (time >= $deadline) {
			print STDERR "land_promote: a $label holds the lock; nothing to do\n";
			exit 0;
		}
		sleep 1;
	}
	return $fh;
}

sub release_lock {
	my ($fh) = @_;
	return unless $fh;
	flock($fh, LOCK_UN);
	close($fh);
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
land_promote.pl - test a source branch and fast-forward a destination to it
  perl scripts/land_promote.pl [--once] [--trunk working] [--main main]
                               [--jobs N] [--nice N] [--timeout 1800]
                               [--lock-wait 180] [--no-restart] [--no-apply]
                               [--dry-run]
  --trunk (alias --from) is the source; --main (alias --to) is the
  destination. The shipped chain is working -> testing -> main:
    land_promote.pl --once --trunk working --main testing --no-apply --no-restart
    land_promote.pl --once --trunk testing --main main
  A candidate promotion passes --no-apply so the primary checkout stays on
  main; --no-restart alone would still fast-forward it. This job holds a
  per-destination promotion lock (waiting up to --lock-wait seconds for another
  promotion of the same destination; testing and main do not wait for each
  other), promotes a tip already recorded as tested without repeating its suite, and
  otherwise runs the release-tier suite for the files changed since main (the
  full nightly suite when the picker cannot scope the delta). Only then does it
  fast-forward the destination and, unless --no-apply, the primary checkout.
  Both tips are pinned by SHA at the start, so a wave landing during the suite
  cannot change what the destination receives. The promotion lock is not the
  land lock, so a wave can keep landing on working while the suite runs or the
  release is applied. It never rebases or integrates a ticket.
USAGE
	exit $code;
}
