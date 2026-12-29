#!/usr/bin/perl

# Drain the landing queue in waves.
#
#   perl scripts/land_coordinator.pl --drain
#   perl scripts/land_coordinator.pl --once --train-size 4 --jobs <lander budget>
#
# The suite's job count defaults to the box's lander budget (see
# scripts/test_budget.pl), not a fixed number.
#   perl scripts/land_coordinator.pl --dry-run
#
# One coordinator per checkout (the lock is in the git common dir). It takes the
# oldest tickets, prescans each against the trunk (a branch that conflicts, has
# merge commits or nothing left is refused from the commit ids alone, before the
# train worktree or the suite), rebases each branch onto the growing tip, bumps
# VERSION per
# branch, regenerates the generated indexes once at the tip, then runs the tests
# that claim the wave's files (the full suite when a path is unclaimed) ONCE on
# the integrated tree, pushes that tree atomically and restarts once. A wave
# that is red is retried once, then split into single-ticket waves so one bad
# branch cannot hold the rest. `--suite-scope full` makes every wave pay for the
# whole suite; the promotion to main runs it in any case.
#
# Refusal triage (LandQueue triage_* in land_lib.pl): suite refusals are
# remembered by fingerprint in the queue dir. One fingerprint refusing two
# tickets is a trunk blocker, not two bad branches: a queued fix for it
# (declared --priority blocker/--fixes-test at enqueue, or auto-detected
# from its diff) lands ALONE, ahead of FIFO, and while it is outstanding
# the rest of the queue parks in `queued` instead of paying suites to be
# refused for the trunk's own failure. Landing the fix clears the blocker.
#
# Why a train: the suite is a couple of minutes and the trunk is one ref. Twelve
# agents do not need twelve suites; they need two or three, and they need the
# trunk to move only when the integrated tree is green.
#
# The coordinator is not a manager utility job: it must be able to land the fix
# when the tree is broken. Run it from systemd (scripts/systemd/).
#
# Exit: 0 drained (some tickets may be refused; the queue is the truth) -
#       2 bad usage. A held coordinator or landing lock is a 0 with a message,
#       because the timer will try again.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Fcntl qw(:flock);
use IO::Select ();
use IPC::Open3 qw(open3);
use POSIX ();
use Symbol qw(gensym);
use File::Path qw(make_path rmtree);
use File::Temp qw(tempdir tempfile);
use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Time::HiRes qw(time);

require "$FindBin::Bin/land_lib.pl";

# Test-only: shrink the in-place retry backoff for t/241 and a constrained CI.
# Production uses the real schedule (scale 1); a bad value falls back to 1.
my $retry_scale = 1;
my $scale_env = $ENV{'JAWNOS_LAND_RETRY_SCALE'};
if (defined $scale_env) {
	$scale_env =~ s/^\s+|\s+$//g;
	$retry_scale = $scale_env + 0 if $scale_env =~ /^(?:\d+(?:\.\d*)?|\.\d+)$/;
}

my %opt = (
	'trunk'         => 'main',
	'train_size'    => 1,
	'jobs'          => LandQueue::suite_jobs(),
	'suite_retries' => 1,
	'suite_scope'   => 'auto',
	'suite_timeout' => 600,
	'coalesce'      => 10,
	'coalesce_quiet' => 2,
	'no_reuse_tested_tree' => 0,
	'restart'       => 1,
	'apply'         => 1,
	'promote_now'   => 0,
	'wait'          => 0,
	'once'          => 0,
);
GetOptions(
	'trunk=s'        => \$opt{'trunk'},
	'train-size=s'   => \$opt{'train_size'},
	'jobs=s'         => \$opt{'jobs'},
	'suite-retries=s'=> \$opt{'suite_retries'},
	'suite-scope=s' => \$opt{'suite_scope'},
	'suite-timeout=s' => \$opt{'suite_timeout'},
	'coalesce=s'    => \$opt{'coalesce'},
	'coalesce-quiet=s' => \$opt{'coalesce_quiet'},
	'no-restart'     => sub { $opt{'restart'} = 0 },
	'no-reuse-tested-tree' => sub { $opt{'no_reuse_tested_tree'} = 1 },
	'no-apply'       => sub { $opt{'apply'} = 0 },
	'promote-now'    => sub { $opt{'promote_now'} = 1 },
	'wait=s'         => \$opt{'wait'},
	'once'           => \$opt{'once'},
	'dry-run'        => \$opt{'dry_run'},
	'help'           => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) unless $opt{'train_size'} =~ /^\d+$/ && $opt{'train_size'} >= 1 && $opt{'train_size'} <= 8;
usage(2) unless $opt{'jobs'} =~ /^\d+$/ && $opt{'jobs'} >= 1 && $opt{'jobs'} <= 256;
usage(2) unless $opt{'suite_retries'} =~ /^\d+$/ && $opt{'suite_retries'} <= 3;
usage(2) unless $opt{'suite_scope'} =~ /^(?:auto|full)$/;
usage(2) unless $opt{'suite_timeout'} =~ /^\d+$/;
usage(2) unless $opt{'coalesce'} =~ /^\d+$/;
usage(2) unless $opt{'coalesce_quiet'} =~ /^\d+$/;
usage(2) unless $opt{'wait'} =~ /^\d+$/;

$ENV{'GIT_EDITOR'} = 'true';

my ($root, $common) = eval { LandQueue::repo() };
if (!$root) {
	my $why = $@ || 'not inside a git worktree';
	$why =~ s/\s+$//;
	logit($why);
	exit 2;
}
my $dir = LandQueue::queue_dir($common);
my $primary = primary_checkout($root);

# This process loaded its code once, at start. A drain can run for hours
# (it loops while the queue is non-empty), and the primary checkout moves
# under it - so stamp the lander files now and exit the drain after a wave
# that finds them changed, letting the timer/kick start a fresh process on
# the new code instead of landing waves with a stale lander.
my @lander_files = map { "$FindBin::Bin/$_" } qw(land_coordinator.pl land_lib.pl);
my $lander_stamp = LandQueue::lander_stamp(@lander_files);

my $clock;
open($clock, '>>', "$common/land-coordinator.lock") or do {
	logit("cannot open $common/land-coordinator.lock: $!");
	exit 2;
};
$clock->autoflush(1);
unless (flock($clock, LOCK_EX | LOCK_NB)) {
	logit('another coordinator drain is running; nothing to do');
	exit 0;
}

my @reaped = LandQueue::reap($dir);
logit('requeued dead running ticket(s): ' . join(', ', @reaped)) if @reaped;

# Best effort before selection, so a hot-file ticket enqueued since the last
# drain is seen as hot. A failure is not fatal: run_wave fetches again.
git_in($root, 'fetch', 'origin', '--quiet');

# A trunk blocker whose paths moved on the trunk since it escalated (a
# hand-land or promoter fix around this coordinator) is stale: clear it
# before selection so a solved blocker cannot park the queue forever.
{
	my @cleared = LandQueue::triage_prune_stale($root, $dir, "origin/$opt{'trunk'}");
	logit('triage: cleared trunk blocker(s) whose paths moved on the trunk: '
		. join(', ', @cleared)) if @cleared;
}

my $split_left = 0;
my $waves = 0;
my $landed = 0;
while (1) {
	my $wave = select_wave($root, $dir, $split_left ? 1 : $opt{'train_size'});
	last unless @$wave;

	if ($opt{'dry_run'}) {
		logit('would land: ' . join(', ', map { $_->{'id'} . ' ' . $_->{'branch'} } @$wave));
		last;
	}

	# Agents enqueue in bursts. Settle before EVERY wave, not once per drain:
	# a drain that lands a first wave in a minute and then immediately starts
	# the next single ticket wastes a whole suite per ticket, when the next
	# burst member is seconds away. The settle waits only until the newest
	# queued ticket is quiet (tickets that queued during the last suite are
	# already old and start at once), capped by --coalesce.
	wait_for_queue_to_settle($dir, $opt{'coalesce'}, $opt{'coalesce_quiet'});
	$wave = select_wave($root, $dir, $split_left ? 1 : $opt{'train_size'});
	last unless @$wave;

	my $result = run_wave($root, $common, $primary, $dir, $wave, \%opt);
	$waves++;
	$landed = 1 if ($result->{'result'} // '') eq 'landed';

	# A moved trunk is not a refusal: re-select, re-fetch and re-integrate after
	# the coordinator's short delay. run_wave caps the retries per wave.
	if (($result->{'result'} // '') eq 'retry') {
		my $delay = $result->{'delay'} // 10;
		logit("the trunk moved under the wave; re-fetching and retrying in ${delay}s");
		sleep($delay);
		next;
	}

	if (($result->{'result'} // '') eq 'red' && @$wave > 1) {
		# Split only this wave: the next N selections are single-ticket, so one bad
		# branch cannot hold the rest. A later enqueue may batch again.
		$split_left = scalar(@$wave);
	}
	elsif ($split_left) {
		$split_left--;
	}

	if (LandQueue::lander_changed($lander_stamp, @lander_files)) {
		logit('the lander changed on disk during this drain; exiting so the next drain runs the new code');
		last;
	}

	last if $opt{'once'};
	last if $result->{'stop'};
}

# The wave just pushed a tip its suite passed; that is exactly what the promoter
# would promote. Asking it now makes the app current in seconds instead of at
# the next fifteen-minute tick. One drain promotes once, at the end, so a batch
# of waves costs one restart. A promoter that is busy or a record that does not
# match the tip still leaves the timer as the safety net.
promote_now($primary, \%opt) if $landed && $opt{'promote_now'};

logit("drained $waves wave(s)") if $waves;
exit 0;

# --- the wave --------------------------------------------------------------

sub select_wave {
	my ($root, $dir, $size) = @_;
	my @queued = grep {
		($_->{'state'} // '') eq 'queued' && LandQueue::due($_)
	} @{ LandQueue::tickets_in_states($dir, 'queued') };
	return [] unless @queued;

	# Triage first: an escalated trunk blocker owns the next wave. Its queued
	# fix lands alone (absolute priority - no train-mates to split off when
	# it goes red, no FIFO wait behind tickets that would only be refused
	# for the trunk's own failure). With no fix queued, tickets provably
	# independent of the blocker (LandQueue::triage_bypass_ok: the gate
	# picker scopes them away from every failing test) still land; the
	# rest park in `queued`. Their agents see the escalation either way.
	my $blockers = LandQueue::triage_blockers($dir);
	my @candidates = @queued;
	if (@$blockers) {
		my %fixer_of;
		for my $t (@queued) {
			my $fp = LandQueue::ticket_blocker_fix($root, $t, $blockers);
			$fixer_of{ $t->{'id'} } = $fp if defined $fp;
		}
		my ($fixer, $blk) = LandQueue::triage_fixer_ticket(\@queued, $blockers, \%fixer_of);
		if (!$fixer) {
			# No queued fix: partition the queue. A ticket bypasses the park
			# only on proof (triage_bypass_ok) that its wave's gate suite
			# cannot run a failing test - the picker's selection for its
			# paths on this tree, the paths the failure named, and what the
			# failing tests claim on the trunk. The fixer, when one queues,
			# still jumps everyone: bypass never delays the unblock.
			my @guard;
			for my $b (@$blockers) {
				push @guard, LandQueue::tests_for_paths_at($root,
					"origin/$opt{'trunk'}", $_) for @{ $b->{'failing_tests'} || [] };
			}
			my @bypass;
			for my $t (@queued) {
				my @changed = LandQueue::changed_files($root, $t->{'base'}, $t->{'sha'});
				my ($scope, $scoped) = LandQueue::suite_scope_for($root, \@changed);
				my ($ok) = LandQueue::triage_bypass_ok(\@changed, $scope, $scoped, $blockers, \@guard);
				push @bypass, $t if $ok;
			}
			if (@bypass) {
				logit('triage: trunk blocker has no queued fix; bypassing the park for '
					. join(', ', map { "$_->{'id'} $_->{'branch'}" } @bypass)
					. ' (their gate suite cannot run the failing test)');
				@candidates = @bypass;
			}
			else {
				my $b = $blockers->[0];
				if (LandQueue::triage_touch_park($dir, $b->{'fingerprint'})) {
					logit("triage: trunk blocker $b->{'fingerprint'} has no queued fix; "
						. 'parking the queue instead of refusing tickets against a red trunk '
						. '(land_status --triage)');
					LandQueue::event($dir, {
						event => 'triage_parked', fingerprint => $b->{'fingerprint'},
					});
				}
				return [];
			}
		} else {
			my $fp = $fixer_of{ $fixer->{'id'} } // $blk->{'fingerprint'};
			if (($fixer->{'blocker_fingerprint'} // '') ne $fp
				|| ($fixer->{'priority'} // '') ne 'blocker') {
				# Stamp the detection so status, the waiters and the landing
				# cleanup all see this ticket as the blocker's fix.
				$fixer->{'blocker_fingerprint'} = $fp;
				$fixer->{'priority'} = 'blocker';
				LandQueue::write_ticket($dir, $fixer);
			}
			logit("triage: ticket $fixer->{'id'} $fixer->{'branch'} fixes trunk blocker $fp; "
				. 'landing it alone, ahead of the queue');
			return [$fixer];
		}
	}

	# No escalated blocker (or only bypass candidates under one): declared
	# priorities jump FIFO (urgent/blocker tickets first), then the oldest
	# tickets, one hot ticket per wave.
	my $ordered = LandQueue::triage_order(\@candidates, {});
	my @pick;
	my $hot = 0;
	for my $t (@$ordered) {
		last if @pick >= $size;
		if (LandQueue::is_hot_ticket($root, $t)) {
			next if $hot;
			$hot = 1;
		}
		push @pick, $t;
	}
	return \@pick;
}

sub newest_submitted {
	my ($tickets) = @_;
	my $newest;
	for my $t (@$tickets) {
		my $at = $t->{'submitted_at'};
		next unless defined $at && $at =~ /^\d+(?:\.\d+)?$/;
		$newest = $at if !defined $newest || $at > $newest;
	}
	return $newest;
}

# Wait for the queue to go quiet instead of sleeping a fixed time. The newest
# queued ticket's submitted_at is the clock: a lone ticket waits about $quiet
# seconds, a burst waits $quiet after its last arrival, and the cap bounds how
# long a continuous stream can hold the first wave. A ticket without a
# timestamp is not something to wait on.
sub wait_for_queue_to_settle {
	my ($dir, $cap, $quiet) = @_;
	return if ($cap // 0) <= 0;
	my @queued = grep { ($_->{'state'} // '') eq 'queued' } @{ LandQueue::tickets_in_states($dir, 'queued') };
	return unless @queued;
	my $newest = newest_submitted(\@queued);
	return unless defined $newest;

	logit("settling the queue for up to $cap s (quiet $quiet s)");
	my $start = time;
	while (1) {
		my $now = time;
		return if $now - $newest >= $quiet;
		return if $now - $start >= $cap;
		select(undef, undef, undef, 0.25);
		my @now_queued = grep { ($_->{'state'} // '') eq 'queued' } @{ LandQueue::tickets_in_states($dir, 'queued') };
		$newest = newest_submitted(\@now_queued);
		return unless defined $newest;
	}
}

# Tests set JAWNOS_LAND_RETRY_SCALE to shrink these waits; 0 is immediate.
sub retry_delay {
	my ($s) = @_;
	my $d = int($s * $retry_scale);
	return $d > 0 ? $d : 0;
}

sub run_wave {
	my ($root, $common, $primary, $dir, $wave, $opt) = @_;

	my $lock = land_lock($common, $opt->{'wait'});
	if (!$lock) {
		logit('the landing gate is held by another process; the queue is safe, try again later');
		return { result => 'busy', stop => 1 };
	}

	my $now = time;
	for my $t (@$wave) {
				if (($t->{'state'} // '') eq 'queued' && defined $t->{'worktree'} && length $t->{'worktree'}) {
					# A queued ticket's claim keeps its slow landing lease while it waits
					# in the queue, so a deep queue does not expire a watching agent.
					LandQueue::claim_worktree_pulse($common, $t->{'worktree'}, phase => 'landing',
						tool => 'land_coordinator', ticket => ($t->{'id'} // ''),
						next => 'landing queue (queued)');
				}
		$t->{'state'}      = 'running';
		$t->{'pid'}        = $$;
		$t->{'started_at'} = $now;
		$t->{'attempts'}   = ($t->{'attempts'} // 0) + 1;
		$t->{'result'}     = { phase => 'integrating' };
		LandQueue::write_ticket($dir, $t);
		if (defined $t->{'worktree'} && length $t->{'worktree'}) {
			LandQueue::claim_worktree_pulse($common, $t->{'worktree'}, phase => 'landing',
				tool => 'land_coordinator', ticket => ($t->{'id'} // ''),
				next => 'landing queue (integrating)');
		}
		LandQueue::event($dir, {
			event => 'started', id => $t->{'id'}, branch => $t->{'branch'},
			wave => [ map { $_->{'id'} } @$wave ],
		});
	}

	my ($frc, $fout) = git_in($root, 'fetch', 'origin', '--quiet');
	if ($frc != 0) {
		requeue($dir, $wave, 60);
		release($lock);
		logit("fetch failed: $fout");
		return { result => 'fetch_failed', stop => 1 };
	}

	# Prescan before the train worktree or the suite: a ticket whose branch
	# conflicts with the trunk (or carries merge commits, or has nothing left)
	# is refused from the commit ids alone, so the agent can rebase and enqueue
	# again at once instead of waiting out a whole wave for the same answer.
	my $trunk_ref = "origin/$opt->{'trunk'}";
	my @live_wave;
	for my $t (@$wave) {
		my ($ok, $class, $why) = LandQueue::prescan_ticket($root, $t, $trunk_ref);
		if (!$ok) {
			refuse_ticket($dir, $t, $class, $why);
			next;
		}
		push @live_wave, $t;
	}
	if (!@live_wave) {
		release($lock);
		return { result => 'nothing_integrated' };
	}
	$wave = \@live_wave;

	# The train must not live under /tmp: the relay deliberately refuses /tmp,
	# and a train there makes t/71 fail for a reason that has nothing to do with
	# the ticket. Use the QA root (the systemd unit leaves it writable), or the
	# home directory for a hand run.
	my $train_root = $ENV{'JAWNOS_QA_ROOT'} || (($ENV{'HOME'} || '.') . '/jawnos-qa');
	$train_root =~ s{/+$}{};
	my $train_parent = "$train_root/train";
	make_path($train_parent) unless -d $train_parent;

	# A coordinator that died can leave a detached train worktree, which
	# worktree_gc would keep. A wave is minutes; an hour is certainly dead.
	if (opendir(my $tdh, $train_parent)) {
		for my $name (grep { /^jawnos-train-/ } readdir $tdh) {
			my $path = "$train_parent/$name";
			next unless -d $path;
			my $age = time - ((stat($path))[9] || 0);
			next if $age < 3600;
			git_in($root, 'worktree', 'remove', '--force', "$path/tree");
			rmtree($path);
		}
		closedir $tdh;
	}

	my $parent = eval { tempdir('jawnos-train-XXXXXX', DIR => $train_parent, CLEANUP => 0) };
	if (!$parent) {
		my $why = $@ || 'tempdir failed';
		$why =~ s/\s+$//;
		requeue($dir, $wave, 60);
		release($lock);
		logit("cannot make the train worktree under $train_parent: $why");
		return { result => 'worktree_failed', stop => 1 };
	}
	my $tmp = "$parent/tree";
	my ($wrc, $wout) = git_in($root, 'worktree', 'add', '--detach', $tmp, "origin/$opt->{'trunk'}");
	if ($wrc != 0) {
		requeue($dir, $wave, 60);
		rmtree($parent);
		release($lock);
		logit("could not make the train worktree: $wout");
		return { result => 'worktree_failed', stop => 1 };
	}

	my (undef, $prev) = git_in($tmp, 'rev-parse', 'HEAD');
	# The trunk tip the wave starts from. An in-place trunk retry diffs the new
	# trunk against it to decide whether the tested tree is still valid.
	my $wave_base = $prev;
	my @integrated;
	my @scope_paths;
	my $integrate_start = time;
	my $hot_in_wave = 0;

	for my $t (@$wave) {
		my $was_hot = LandQueue::is_hot_ticket($root, $t);
		if ($was_hot && $hot_in_wave) {
			refuse_ticket($dir, $t, 'hot', 'another hot-file branch is already in this wave');
			next;
		}
		my ($ok, $class, $why, $version, $subject, $tip) =
			integrate_ticket($root, $tmp, $t, $prev, $opt);
		if (!$ok) {
			refuse_ticket($dir, $t, $class, $why);
			next;
		}
		$hot_in_wave = 1 if $was_hot;
		$prev = $tip;
		push @scope_paths, LandQueue::changed_files($root, $t->{'base'}, $t->{'sha'});
		push @integrated, {
			ticket => $t, version => $version, subject => $subject, tip => $tip,
		};
	}

	if (!@integrated) {
		cleanup_train($root, $tmp, $parent);
		release($lock);
		return { result => 'nothing_integrated' };
	}

	my $integrate_ms = int((time - $integrate_start) * 1000);
	regenerate($root, $tmp);
	# The tickets name what the wave changed; the picker maps that to the tests
	# that claim those files, in gate mode (see LandQueue::suite_scope_for):
	# registry files select their pins, a new file its directory siblings,
	# and whole-tree audits are deferred - the release promotion still runs
	# its release tier on main, so a fast working gate cannot become the
	# only gate on a release.
	my ($scope, $scoped, $sel) = suite_scope($tmp, \@scope_paths, $opt);
	my $test_count = $scope eq 'paths' ? scalar(@$scoped)
		: $scope eq 'full' && $sel && ref $sel->{'tests'} eq 'ARRAY'
			? scalar(@{ $sel->{'tests'} }) : undef;
	my @gate_unmapped = ($sel && ref $sel->{'unmapped'} eq 'ARRAY' && $scope ne 'full')
		? @{ $sel->{'unmapped'} } : ();
	my %scope_event = (
		(defined $test_count ? (tests => $test_count) : ()),
		(@gate_unmapped ? (gate_unmapped => [@gate_unmapped]) : ()),
	);
	if (@gate_unmapped) {
		logit('gate selection left ' . scalar(@gate_unmapped)
			. ' path(s) to the t/00-load pin (promotion runs the full suite): '
			. join(', ', @gate_unmapped[0 .. ($#gate_unmapped > 4 ? 4 : $#gate_unmapped)]));
	}
	my $scope_note = $scope eq 'full' ? "the wave's suite is the full suite"
		: $scope eq 'none' ? 'no test observes this wave; the suite is skipped'
		: 'the wave\'s suite is scoped to ' . scalar(@$scoped) . ' test(s)';
	logit($scope_note) if $scope ne 'full' || !$opt->{'apply'};
	# The suite is the long stage: stamp it (with the selection's scope and
	# size) so the panel shows live progress through the wave, not a bare
	# "running" from the first minute to the push.
	LandQueue::stamp_phase($dir, [ map { $_->{'ticket'} } @integrated ], 'suite',
		scope => $scope, (defined $test_count ? (tests => $test_count) : ()));
	my $suite_start = time;
	my $suite_class = 'pass';
	my @failed;
	my $attempts = 0;

	# Claim the box for the wave. The live lease is what stops iterate suites
	# from starting new children while the landing gate is running, and the
	# retry below lives under it too. It is an optimization, so a refused write
	# is a warning and the suite runs anyway.
	my $leased = eval { TestBudget::gate_write($opt->{'jobs'}) };
	logit('could not take the suite gate lease; the suite runs anyway')
		unless $leased;

	my @progress_ids = map { $_->{'ticket'}{'id'} } @integrated;
	my $suite_progress_file = "$parent/test-progress.json";
	unlink $suite_progress_file;
	LandQueue::progress_clear($dir);
	my $progress_tick = sub {
		my ($done, $total) = @_;
		LandQueue::progress_write($dir, {
			tickets => [@progress_ids],
			done => int($done // 0),
			total => int($total // 0),
		});
	};
	my ($sok, $sout);
	# The eval is only there to clear the lease: a die in the suite must not
	# leave iterate suites waiting on a coordinator that is gone.
	my $suite_ran = eval {
		($sok, $sout) = run_suite($root, $tmp, $opt->{'jobs'}, $scoped, $opt->{'suite_timeout'},
			$suite_progress_file, $progress_tick);
		if (!$sok) {
			# Name the files first: a targeted retry is both cheaper and the
			# honest test of whether the box was busy or the tree is broken.
			@failed = LandQueue::suite_failed_tests($sout);
			if ($sout =~ /run_tests_fork: suite timed out|Result: FAIL \(suite timeout\)/i) {
				# The wall-clock cap already spent the landing budget on a stuck
				# suite (often a slot wait); retrying would spend it again.
				$suite_class = 'timeout';
				logit('the suite timed out; refusing without a retry');
			}
			elsif ($opt->{'suite_retries'} > 0) {
				if (@failed) {
					logit('retrying only ' . scalar(@failed) . ' failed test(s)');
					my ($rok, $rout) = run_suite($root, $tmp, $opt->{'jobs'}, \@failed, $opt->{'suite_timeout'},
						$suite_progress_file, $progress_tick);
					$attempts++;
					if ($rok) {
						# The tree is fine; the first run lost to load.
						$sok = 1;
						$suite_class = 'load';
					}
					else {
						# Refuse with the focused output, not the whole run.
						$sout = $rout;
						$suite_class = 'deterministic';
					}
				}
				else {
					# No per-file answer (the runner died): the old whole-selection
					# retry, still bounded by --suite-retries.
					while (!$sok && $attempts < $opt->{'suite_retries'}) {
						$attempts++;
						logit("the suite named no failing file; retrying the whole selection ($attempts)");
						($sok, $sout) = run_suite($root, $tmp, $opt->{'jobs'}, $scoped, $opt->{'suite_timeout'},
							$suite_progress_file, $progress_tick);
					}
					$suite_class = $sok ? 'load' : 'unknown';
				}
			}
			else {
				$suite_class = @failed ? 'deterministic' : 'unknown';
			}
		}
		1;
	};
	my $suite_err = $@;
	TestBudget::gate_clear();
	LandQueue::progress_clear($dir);
	die $suite_err if !$suite_ran;

	my $suite_ms = int((time - $suite_start) * 1000);
	# The record keeps a readable sample; the retry already named them all.
	my @failed_record = @failed > 20 ? @failed[0 .. 19] : @failed;

	if (!$sok) {
		my $tail = LandQueue::suite_failure_summary($sout);
		if (@$wave > 1) {
			requeue($dir, $wave, 0);
			cleanup_train($root, $tmp, $parent);
			release($lock);
			LandQueue::event($dir, {
				event => 'wave', size => scalar(@$wave),
				tickets => [ map { $_->{'id'} } @$wave ],
				integrate_ms => $integrate_ms, suite_ms => $suite_ms,
				jobs => $opt->{'jobs'}, suite => $scope, result => 'red', retries => $attempts,
				suite_class => $suite_class, failed_tests => \@failed_record, %scope_event,
			});
			logit("the integrated suite is red; splitting the wave and retrying one branch at a time");
			return { result => 'red' };
		}
		for my $i (@integrated) {
			refuse_ticket($dir, $i->{'ticket'}, 'suite', $tail, $sout,
				{ trunk_sha => $wave_base });
		}
		cleanup_train($root, $tmp, $parent);
		release($lock);
		LandQueue::event($dir, {
			event => 'wave', size => 1,
			tickets => [ map { $_->{'id'} } @$wave ],
			integrate_ms => $integrate_ms, suite_ms => $suite_ms,
			jobs => $opt->{'jobs'}, suite => $scope, result => 'red', retries => $attempts,
			suite_class => $suite_class, failed_tests => \@failed_record, %scope_event,
		});
		return { result => 'red' };
	}

	local $ENV{'JAWNOS_SUITE_ALREADY_RUN'} = 1;
	LandQueue::stamp_phase($dir, [ map { $_->{'ticket'} } @integrated ], 'pushing');
	my ($prc, $pout) = git_in($tmp, 'push', 'origin', "HEAD:refs/heads/$opt->{'trunk'}");
	my $push_class   = '';
	my $push_msg     = '';
	my $suite_reused = 0;
	my $net_tries    = 0;

	my $emit_wave = sub {
		my ($class, $msg) = @_;
		LandQueue::event($dir, {
			event => 'wave', size => scalar(@$wave),
			tickets => [ map { $_->{'id'} } @$wave ],
			integrate_ms => $integrate_ms, suite_ms => $suite_ms,
			jobs => $opt->{'jobs'}, suite => $scope, result => 'push_rejected',
			push_class => $class, push_message => $msg, retries => $attempts,
			suite_class => $suite_class, failed_tests => \@failed_record, %scope_event,
			($suite_reused ? (suite_reused => 1) : ()),
		});
	};

	# The land lock is held and the tested tree is still in $tmp, so a failed
	# push can be retried here. A network blip or a moved trunk does not
	# invalidate the suite; only a rebase that changes a tested path does.
	while ($prc != 0) {
		$push_class = LandQueue::push_failure_class($pout);
		$push_msg   = push_message($pout);

		if ($push_class eq 'network') {
			# Back off 30 s, then 60 s; the third failure is refused as blocked.
			$net_tries++;
			last if $net_tries >= 3;
			my $delay = retry_delay($net_tries == 1 ? 30 : 60);
			logit("the push hit a network failure; retrying in ${delay}s: $push_msg");
			select(undef, undef, undef, $delay);
			($prc, $pout) = git_in($tmp, 'push', 'origin', "HEAD:refs/heads/$opt->{'trunk'}");
			next;
		}

		if ($push_class eq 'trunk') {
			# Two in-place retries. The cap is the ticket's push_retries, so a
			# wave requeued by a conflict still stops after the same count.
			my $tries = 0;
			for my $t (@$wave) {
				$tries = $t->{'push_retries'} // 0 if ($t->{'push_retries'} // 0) > $tries;
			}
			last if $tries >= 2;
			for my $t (@$wave) {
				next unless ($t->{'state'} // '') eq 'running';
				$t->{'push_retries'} = ($t->{'push_retries'} // 0) + 1;
				LandQueue::write_ticket($dir, $t);
			}

			my ($frc, $fout) = git_in($tmp, 'fetch', 'origin', '--quiet');
			my ($rrc, $rout);
			if ($frc != 0) {
				($rrc, $rout) = (1, "fetch failed: $fout");
			}
			else {
				($rrc, $rout) = git_in($tmp, 'rebase', "origin/$opt->{'trunk'}");
				git_in($tmp, 'rebase', '--abort') if $rrc != 0;
			}
			if ($rrc != 0) {
				requeue($dir, $wave, retry_delay(10));
				cleanup_train($root, $tmp, $parent);
				release($lock);
				$emit_wave->('trunk', $push_msg);
				logit("the trunk moved under the wave; requeued for a short retry: $rout");
				return { result => 'retry', stop => 0, delay => retry_delay(10) };
			}

			# The rebase was clean. If it changed a file the wave was tested
			# against, the suite no longer covers this tree, so the next drain
			# must re-run it. A disjoint trunk change leaves the suite valid.
			my ($drc, $trunk_diff) = git_in($tmp, 'diff', '--name-only',
				"$wave_base..origin/$opt->{'trunk'}");
			my %scope = map { $_ => 1 } @scope_paths;
			my @overlap = grep { length && $scope{$_} } split /\n/, ($trunk_diff // '');
			if ($opt->{'no_reuse_tested_tree'} || $drc != 0 || @overlap) {
				requeue($dir, $wave, retry_delay(10));
				cleanup_train($root, $tmp, $parent);
				release($lock);
				$emit_wave->('trunk', $push_msg);
				my $why = $opt->{'no_reuse_tested_tree'}
					? '--no-reuse-tested-tree is set'
					: $drc != 0 ? "could not diff the new trunk: $trunk_diff"
					: 'the new trunk changed ' . join(', ', @overlap);
				logit("the trunk moved and $why; requeued to re-run the suite");
				return { result => 'retry', stop => 0, delay => retry_delay(10) };
			}

			$suite_class  = 'reused';
			$suite_reused = 1;
			($prc, $pout) = git_in($tmp, 'push', 'origin', "HEAD:refs/heads/$opt->{'trunk'}");
			next;
		}

		last;
	}

	if ($prc != 0) {
		if ($push_class eq 'trunk') {
			# Two retries spent; refuse as blocked so a continually moving
			# trunk cannot spin the drain.
			for my $i (@integrated) {
				refuse_ticket($dir, $i->{'ticket'}, 'blocked',
					"the trunk kept moving during the push ($push_msg); enqueue again", $pout);
			}
			cleanup_train($root, $tmp, $parent);
			release($lock);
			$emit_wave->('trunk', $push_msg);
			logit('the trunk moved through two retries; the tickets were refused as blocked');
			return { result => 'push_rejected', stop => 0 };
		}

		if ($push_class eq 'network') {
			# Three network attempts in this drain; refuse as blocked.
			for my $i (@integrated) {
				refuse_ticket($dir, $i->{'ticket'}, 'blocked',
					"the push kept failing on the network after $net_tries attempts ($push_msg)", $pout);
			}
			cleanup_train($root, $tmp, $parent);
			release($lock);
			$emit_wave->('network', $push_msg);
			logit("the network push failed $net_tries times; the tickets were refused as blocked");
			return { result => 'push_rejected', stop => 0 };
		}

		# guard or other: deterministic. Refusing every integrated ticket and
		# continuing keeps one broken guard from holding the queue 379 times.
		for my $i (@integrated) {
			refuse_ticket($dir, $i->{'ticket'}, 'guard', $push_msg, $pout);
		}
		cleanup_train($root, $tmp, $parent);
		release($lock);
		$emit_wave->($push_class, $push_msg);
		logit("the push guard refused the wave; the tickets are refused and the drain continues: $push_msg");
		return { result => 'push_rejected', stop => 0 };
	}

	my $finished = time;
	my (undef, $tested) = git_in($tmp, 'rev-parse', 'HEAD');
	# The wave gate is the non-nightly suite; the promoter must not trust this
	# record as a release gate (it runs --nightly itself).
	LandQueue::tested_write($dir, $tested,
		trunk => $opt->{'trunk'}, size => scalar(@integrated), scope => $scope,
		nightly => 0, ($suite_reused ? (reused => 1) : ()));
	for my $i (@integrated) {
		my $t = $i->{'ticket'};
		my $wait = ($t->{'started_at'} // $finished) - ($t->{'submitted_at'} // $finished);
		# A landed fix clears the trunk blocker it was chosen for (or whose
		# paths it touched) before the queue selects again.
		my @changed = LandQueue::changed_files($root, $t->{'base'}, $t->{'sha'});
		my @cleared = LandQueue::triage_clear_for_landed($dir, $t, \@changed);
		for my $fp (@cleared) {
			logit("triage: $t->{'branch'} landed and cleared trunk blocker $fp");
			LandQueue::broadcast_emergency($root, 'land_coordinator',
				"trunk blocker cleared: $fp - fixed by $t->{'branch'} landing; the landing queue resumes");
		}
		mark_landed($dir, $t, $i->{'version'}, $i->{'subject'}, $i->{'tip'}, $wait, $finished);
		complete_ticket_jobs($dir, $root, $t);
		release_ticket_claim($t, 'landed');
		git_in($root, 'push', 'origin', '--delete', $t->{'branch'});
	}

	# A working-trunk coordinator must not move the primary checkout: the app
	# follows main, and only the promotion job moves it. --no-apply is that mode.
	# A ticket enqueued with --allow-dirty asked for exactly this: land on the
	# trunk, but never fast-forward the primary over its uncommitted work.
	my $wave_allow_dirty = (grep { (($_->{'ticket'} || {})->{'allow_dirty'}) } @integrated) ? 1 : 0;
	my ($applied, $apply_why) = ($opt->{'apply'} && !$wave_allow_dirty) ? apply_primary($primary, $opt->{'trunk'}) : (1, '');
	if ($wave_allow_dirty && $opt->{'apply'}) {
		logit('a ticket in this wave landed with --allow-dirty: the primary is left for promotion, not fast-forwarded over its uncommitted work');
	}
	my $restart = 'skipped';
	my $last = $integrated[-1];
	my ($restart_needed, $runtime_assets) = LandQueue::landing_restart_plan(\@scope_paths);
	if ($opt->{'apply'} && $applied && $opt->{'restart'}) {
		if (!$restart_needed) {
			# JS, CSS and templates are read from disk per request: the
			# fast-forwarded primary already serves them. Mark the move so a
			# running worker re-hashes the asset parts and pushes them.
			my $marked = LandQueue::touch_asset_revision();
			$restart = $runtime_assets ? ($marked ? 'assets' : 'assets_unmarked') : 'none';
			logit($runtime_assets
				? ($marked ? 'assets only: marked for a live update (no restart)'
				           : 'assets only: no restart (could not write the update marker)')
				: ($marked ? 'no runtime change: marked (no restart)'
				           : 'no runtime change: no restart (could not write the update marker)'));
		}
		else {
			my ($ok, $why) = restart_once($primary, $last->{'version'}, $last->{'subject'});
			$restart = $ok ? 'ok' : 'failed';
			logit("the restart failed: $why") if !$ok;
		}
	}
	elsif ($opt->{'apply'} && !$applied) {
		logit("landed, but the primary checkout did not take it: $apply_why");
	}

	# The coding index follows the landed trunk on the dev box. The train is
	# still the tip the push wrote, so this is the same commit the coding agents
	# branch from. Best effort: a machine without an index does nothing.
	refresh_code_index($primary, $tmp, $opt->{'trunk'});
	cleanup_train($root, $tmp, $parent);

	release($lock);
	LandQueue::event($dir, {
		event => 'wave', size => scalar(@integrated),
		tickets => [ map { $_->{'ticket'}{'id'} } @integrated ],
		integrate_ms => $integrate_ms, suite_ms => $suite_ms,
		jobs => $opt->{'jobs'}, suite => $scope, result => 'landed', retries => $attempts,
		suite_class => $suite_class, failed_tests => \@failed_record, %scope_event,
		($suite_reused ? (suite_reused => 1) : ()),
		apply => $opt->{'apply'} ? ($applied ? 'ok' : 'blocked') : 'skipped', restart => $restart,
	});
	my $n = scalar @integrated;
	logit("landed $n branch(es) in one wave: "
		. join(', ', map { $_->{'ticket'}{'branch'} } @integrated));
	return { result => 'landed' };
}

sub promote_now {
	my ($primary, $opt) = @_;
	my $script = "$primary/scripts/land_promote.pl";
	if (!-f $script) {
		logit("promote now: $script is missing; the testing timer will get it");
		return;
	}
	# Move the candidate, never main: the release is the weekly timer's job, and
	# skipping testing would put main ahead of the tier it promotes from. The
	# candidate promotion must not apply to the primary (--no-apply) or restart.
	my ($rc, $out) = LandQueue::run_cmd($^X, $script, '--once',
		'--trunk', 'working', '--main', 'testing',
		'--no-apply', '--no-restart', '--jobs', $opt->{'jobs'});
	for my $line (split /\n/, $out // '') {
		next unless length $line;
		logit("promote now: $line");
	}
	logit("promote now: the promoter exited $rc") if $rc != 0;
}

# --- integrating one ticket ------------------------------------------------

sub integrate_ticket {
	my ($root, $tmp, $t, $prev, $opt) = @_;
	# keep git's messages in one language: the empty-patch guard below reads them
	local $ENV{'LC_ALL'} = 'C';
	my $sha = $t->{'sha'} // '';
	return (0, 'stale', 'the ticket has no sha') unless length $sha;

	my ($erc, $eout) = git_in($root, 'cat-file', '-e', "$sha^{commit}");
	return (0, 'stale', "the ticket's commit $sha is not in the repository; enqueue again")
		if $erc != 0;

	my (undef, $base) = git_in($root, 'merge-base', "origin/$opt->{'trunk'}", $sha);
	return (0, 'stale', "cannot find the merge base of $sha with origin/$opt->{'trunk'}")
		unless defined $base && length $base;

	# The docs gate: a changed source path named by a tracked doc needs one of
	# those docs updated in the same branch, or a one-line accepted reason in
	# scripts/docs_gate_accepted.json. Enqueue's preflight checks first; this
	# catches a bypassed preflight or a ticket enqueued by an older worker.
	my $docs_gate = "$root/scripts/docs_gate.pl";
	if (-f $docs_gate) {
		my ($grc, $gout) = LandQueue::run_in($root, $^X, $docs_gate,
			'--root', $root, '--range', "$base..$sha", '--rev', $sha);
		if ($grc != 0) {
			my $why = (defined $gout && length $gout) ? $gout : "docs_gate exited $grc";
			return (0, 'docs', "the docs gate refused the branch:\n$why");
		}
	}

	# The taste gate: a changed suggestion/autocomplete source must filter
	# private apps (jawn-oracle Tier A); enqueue's preflight checks first.
	my $taste_gate = "$root/scripts/taste_gate.pl";
	if (-f $taste_gate) {
		my ($grc, $gout) = LandQueue::run_in($root, $^X, $taste_gate,
			'--root', $root, '--range', "$base..$sha", '--rev', $sha);
		if ($grc != 0) {
			my $why = (defined $gout && length $gout) ? $gout : "taste_gate exited $grc";
			return (0, 'taste', "the taste gate refused the branch:\n$why");
		}
	}

	# The charm gate: promoted source charm rules block new or changed flat and
	# corporate error copy; accepted legacy findings stay explicit and expiring.
	my $charm_gate = "$root/scripts/charm_gate.pl";
	if (-f $charm_gate) {
		my ($grc, $gout) = LandQueue::run_in($root, $^X, $charm_gate,
			'--root', $root, '--range', "$base..$sha", '--rev', $sha);
		if ($grc != 0) {
			my $why = (defined $gout && length $gout) ? $gout : "charm_gate exited $grc";
			return (0, 'charm', "the charm gate refused the branch:\n$why");
		}
	}

	my ($mrc, $merges) = git_in($root, 'rev-list', '--merges', '--count', "$base..$sha");
	return (0, 'rebase', 'the branch contains merge commits; rebase it linear before enqueueing')
		if $mrc == 0 && ($merges // 0) > 0;

	my ($crc, $count) = git_in($root, 'rev-list', '--count', "$base..$sha");
	return (0, 'nothing', 'the branch has no commits left to land; it is already on the trunk')
		if $crc == 0 && ($count // 0) == 0;

	my (undef, $train_before) = git_in($tmp, 'rev-parse', 'HEAD');
	my ($prc, $pout) = git_in($tmp, 'cherry-pick', '--allow-empty', "$base..$sha");
	while ($prc != 0) {
		my (undef, $unmerged) = git_in($tmp, 'diff', '--name-only', '--diff-filter=U');
		my @unmerged = grep { length } split /\n/, $unmerged;
		my @code = grep {
			!LandQueue::is_generated_path($_) && !LandQueue::is_doc_path($_)
		} @unmerged;
		if (@unmerged && !@code) {
			# VERSION, the changelog and the regenerated index/protocols belong to
			# the train. Keep its copy; the bump, the changelog append and
			# regenerate() below write the branch's meaning back at the tip. Doc
			# conflicts are shared append-only notes: keep both sides.
			for my $path (@unmerged) {
				if (LandQueue::is_generated_path($path)) {
					git_in($tmp, 'checkout', '--ours', '--', $path);
				} else {
					my ($ok, $why) = LandQueue::resolve_doc_union($tmp, $path);
					if (!$ok) {
						git_in($tmp, 'cherry-pick', '--abort');
						return (0, 'rebase', "the branch conflicts with the train ($path) and the doc union merge failed: $why");
					}
				}
			}
			git_in($tmp, 'add', '--', @unmerged);
			($prc, $pout) = git_in($tmp, 'cherry-pick', '--continue');
			next;
		}
		if (!@unmerged && $pout =~ /previous cherry-pick is now empty/i) {
			# The branch still carries a commit the trunk already has under
			# another sha - it landed from an earlier ticket, and re-enqueueing
			# kept the original commit in the branch. That is not a conflict:
			# skip the empty patch and carry on with the rest of the branch.
			($prc, $pout) = git_in($tmp, 'cherry-pick', '--skip');
			next;
		}
		git_in($tmp, 'cherry-pick', '--abort');
		my $files = @unmerged ? join(', ', @unmerged) : 'unknown files';
		return (0, 'rebase', "the branch conflicts with the train ($files); "
			. 'rebase it onto the new trunk and enqueue again '
			. '(perl scripts/coding_rebase.pl fetches and rebases the worktree; resolve its named files, '
			. 'then run it with --continue)');
	}
	my (undef, $train_after) = git_in($tmp, 'rev-parse', 'HEAD');
	return (0, 'nothing', 'the branch has no commits left to land; it is already on the trunk')
		if $train_after eq $train_before;

	my ($brc, $bump) = LandQueue::run_in($tmp, $^X, "$tmp/scripts/version_bump.pl");
	return (0, 'bump', "version_bump.pl failed: $bump") if $brc != 0;
	my @versions = ($bump // '') =~ /(\d+\.\d+\.\d+)/g;
	my $version = $versions[-1] // '';
	return (0, 'bump', "version_bump.pl printed no version: $bump")
		unless $version =~ /^\d+\.\d+\.\d+$/;

	my @fw_version_files = grep { -f "$tmp/$_" } qw(jt/VERSION jw/VERSION jp/alarmclock/VERSION);
	if (-f "$tmp/scripts/fw_bump.pl" && @fw_version_files) {
		my ($frc, $fout) = LandQueue::run_in($tmp, $^X, "$tmp/scripts/fw_bump.pl",
			'--sync', '--from', $prev, '--house', $version);
		return (0, 'bump', "fw_bump.pl failed: $fout") if $frc != 0;
	}

	my (undef, $subject) = git_in($tmp, 'log', '-1', '--format=%s');
	my (undef, $body)    = git_in($tmp, 'log', '-1', '--format=%b');
	$subject =~ s/^\s*v\d+\.\d+\.\d+\s+-\s+//;
	$subject =~ s/\s+$//;
	return (0, 'commit', 'the branch tip has no subject') unless length $subject;
	$body =~ s/\s+$//;

	# Record what landed here, not in each branch: every ticket edits the top of
	# docs/CHANGELOG.md, so a changelog hunk carried by every branch would
	# conflict on the next cherry-pick. The tip is about to take the versioned
	# subject, so its entry is written in that form; any earlier commits in the
	# branch keep their own subject, as they do in the trunk.
	my @landed;
	my (undef, $landed_log) = git_in($tmp, 'log', '--date=short',
		'--format=%ad%x09%s', "$train_before..$train_after");
	for my $line (split /\n/, $landed_log // '') {
		my ($date, $entry_subject) = split /\t/, $line, 2;
		next unless defined $entry_subject && length $entry_subject;
		push @landed, { date => $date, subject => $entry_subject };
	}
	$landed[0]{'subject'} = "v$version - $subject" if @landed;
	my $changelog_added = LandQueue::append_changelog($tmp, \@landed);

	git_in($tmp, 'add', '--', 'VERSION', @fw_version_files);
	git_in($tmp, 'add', '--', 'docs/CHANGELOG.md') if $changelog_added;
	my ($fh, $msg) = tempfile(UNLINK => 1, SUFFIX => '.msg');
	print $fh "v$version - $subject" . (length $body ? "\n\n$body" : '');
	close $fh;

	# A dirty primary blocks this box's apply, not the trunk. The commit is in
	# the train worktree and never touches the primary, so the guard's reason
	# for refusing does not apply here.
	local $ENV{'JAWNOS_ALLOW_DIRTY_PRIMARY'} = 1;
	my ($amrc, $amout) = git_in($tmp, 'commit', '--amend', '-F', $msg);
	unlink $msg;
	return (0, 'commit', "amending the train tip failed: $amout") if $amrc != 0;

	my (undef, $tip) = git_in($tmp, 'rev-parse', 'HEAD');
	return (1, '', '', $version, $subject, $tip);
}

sub regenerate {
	my ($root, $tmp) = @_;
	# The train's own copies: these scripts read the tree above themselves, and
	# the primary's copy would read the primary instead of the train.
	if (-f "$tmp/scripts/agent_help.pl") {
		my ($rc, $out) = LandQueue::run_in($tmp, $^X, "$tmp/scripts/agent_help.pl", '--write-index');
		logit("agent_help --write-index failed: $out") if $rc != 0;
	}
	if (-f "$tmp/scripts/bake_agents_rules.pl" && -f "$tmp/AGENTS.md") {
		my ($rc, $out) = LandQueue::run_in($tmp, $^X, "$tmp/scripts/bake_agents_rules.pl");
		logit("bake_agents_rules failed: $out") if $rc != 0;
	}
	my (undef, $dirty) = git_in($tmp, 'status', '--porcelain');
	return unless length $dirty;
	git_in($tmp, 'add', '-A');
	local $ENV{'JAWNOS_ALLOW_DIRTY_PRIMARY'} = 1;
	my ($rc, $out) = git_in($tmp, 'commit', '--amend', '--no-edit');
	logit("could not fold the regenerated indexes into the tip: $out") if $rc != 0;
}

# Best-effort Coding-agent index refresh after a wave. The index is machine
# local and only exists on the dev box; when this machine has one, build only
# the delta the wave just landed. The train worktree is the pushed tip, so the
# index follows the same commit the coding agents branch from. A build already
# running holds its own lock and is left alone; the child is bounded so a slow
# or missing embedding model can never hold the landing.
sub refresh_code_index {
	my ($primary, $train, $trunk) = @_;
	# Only the landed trunk (working) is what the coding agents branch from; a
	# main-trunk run must not flip the index back to main.
	return unless (defined $trunk ? $trunk : '') eq 'working';
	return unless defined $primary && length $primary && -f "$primary/run/code_index.db";
	my $script = "$primary/scripts/code_index.pl";
	return unless -f $script;
	require POSIX;
	require File::Spec;
	my $pid = fork();
	return unless defined $pid;
	if (!$pid) {
		open(STDOUT, '>', File::Spec->devnull);
		open(STDERR, '>', File::Spec->devnull);
		exec($^X, $script, '--build', '--if-due', '--repo', $train,
			'--build-timeout', '30', '--connect-timeout', '4') or POSIX::_exit(127);
	}
	my $deadline = time + 90;
	while (1) {
		my $done = waitpid($pid, POSIX::WNOHANG());
		if ($done == $pid) {
			# A skipped build (nothing due, or another build holds the lock) exits
			# 0; a missing flag or a crashed child is a log line, never a failed
			# landing.
			logit('code index refresh failed') if ($? >> 8) != 0;
			return;
		}
		last if time >= $deadline;
		select(undef, undef, undef, 0.25);
	}
	kill 'TERM', $pid;
	select(undef, undef, undef, 0.5);
	kill 'KILL', $pid;
	waitpid($pid, 0);
	logit('code index refresh timed out; the slow loop will catch up');
	return;
}

sub run_suite {
	my ($root, $tmp, $jobs, $tests, $suite_timeout, $progress_file, $progress_tick) = @_;
	# An empty list is a real answer (no test observes this wave), not "run
	# everything": run_tests.pl with no arguments boots the whole suite.
	return (1, '') if defined $tests && !@$tests;
	my @args = defined $tests ? @$tests : ();
	unlink $progress_file if defined $progress_file && length $progress_file;
	# A landing is what the agents are waiting on, so ask the runner for the
	# reserved land role and leave the children at the caller's priority.
	local $ENV{'JAWNOS_TEST_ROLE'} = 'land';
	local $ENV{'JAWNOS_SUITE_TIMEOUT'};
	$ENV{'JAWNOS_SUITE_TIMEOUT'} = $suite_timeout
		if defined $suite_timeout && length $suite_timeout;
	local $ENV{'JAWNOS_TEST_PROGRESS_FILE'};
	$ENV{'JAWNOS_TEST_PROGRESS_FILE'} = $progress_file
		if defined $progress_file && length $progress_file;
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	my @role = LandQueue::suite_role_args("$tmp/scripts/run_tests.pl");
	my $err = gensym;
	my $old = getcwd();
	chdir $tmp or return (0, "cannot enter $tmp: $!");
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, "$tmp/scripts/run_tests.pl",
		'--jobs', $jobs, '--nice', '0', @role, @args) };
	chdir $old;
	return (0, "run_tests: " . ($@ || 'could not start')) unless $pid;
	close $in;

	# Stream the output while polling the runner's progress file. The suite
	# reports each finished test's done/total there, so the queue's progress
	# sidecar follows the run instead of jumping from 0 to the total at the end.
	my ($last_done, $last_total) = ('', '');
	my $update = sub {
		return unless defined $progress_file && length $progress_file;
		open(my $fh, '<:raw', $progress_file) or return;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $rec = eval { JSON::PP->new->decode($raw // '') };
		return unless ref $rec eq 'HASH';
		my ($done, $total) = ($rec->{'done'}, $rec->{'total'});
		return unless defined $done && $done =~ /^\d+$/
			&& defined $total && $total =~ /^\d+$/;
		return if "$done/$total" eq "$last_done/$last_total";
		($last_done, $last_total) = ($done, $total);
		$progress_tick->($done, $total) if $progress_tick;
	};
	$update->();

	my $sel = IO::Select->new($out, $err);
	my ($stdout, $stderr) = ('', '');
	my ($reaped, $status) = (0, 0);
	my $out_fd = fileno($out);
	while ($sel->count || !$reaped) {
		for my $fh ($sel->can_read(0.25)) {
			my $n = sysread($fh, my $buf, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $stdout .= $buf }
			else { $stderr .= $buf }
		}
		$update->();
		if (!$reaped) {
			my $p = waitpid($pid, POSIX::WNOHANG());
			if ($p == $pid || $p < 0) { $reaped = 1; $status = $?; }
		}
	}
	close $out;
	close $err;
	if (!$reaped) { waitpid($pid, 0); $status = $?; }
	$update->();
	unlink $progress_file if defined $progress_file && length $progress_file;
	$stdout =~ s/\s+$//;
	$stderr =~ s/\s+$//;
	my $all = $stdout;
	$all .= (length $all ? "\n" : '') . $stderr if length $stderr;
	return (($status >> 8) == 0, $all);
}

# Which tests observe this wave: LandQueue::suite_scope_for (the shared
# gate-mode picker), unless --suite-scope full pins every wave to the whole
# suite. Returns (scope, tests, selection).
sub suite_scope {
	my ($tmp, $paths, $opt) = @_;
	return ('full', undef, undef) if ($opt->{'suite_scope'} // 'auto') eq 'full';
	return LandQueue::suite_scope_for($tmp, $paths);
}


# --- state -----------------------------------------------------------------

sub mark_landed {
	my ($dir, $t, $version, $subject, $tip, $wait, $finished) = @_;
	$t->{'state'}       = 'landed';
	$t->{'pid'}         = 0;
	$t->{'finished_at'} = $finished;
	$t->{'result'} = {
		code => 0, version => $version, subject => $subject, sha => $tip,
		message => "landed v$version - $subject",
	};
	# Finish the task-timing record: the claim snapshot at landing (its worktree
	# claim is released just after this), the queue wait and land time, and the
	# wall time from the thread's original privacy_scope call when known (else
	# the claim start) to the landing. The record stays on the ticket for
	# background timing; the worktree stamp and the landed event carry it too.
	my $task = ref $t->{'task'} eq 'HASH' ? { %{ $t->{'task'} } } : {};
	if (defined $t->{'worktree'} && length $t->{'worktree'} && !$t->{'remote'}) {
		my $snap = LandQueue::task_claim_snapshot(
			LandQueue::worktree_claim($common, $t->{'worktree'}));
		for my $k (keys %$snap) {
			$task->{$k} = $snap->{$k}
				if !exists $task->{$k} || $k eq 'claim_pulse_count'
					|| $k eq 'claim_last_pulse' || $k eq 'claim_phase';
		}
	}
	$task->{'enqueued_at'} = int($t->{'submitted_at'})
		if defined $t->{'submitted_at'} && "$t->{'submitted_at'}" =~ /^\d+$/;
	$task->{'land_started_at'} = int($t->{'started_at'})
		if defined $t->{'started_at'} && "$t->{'started_at'}" =~ /^\d+$/ && $t->{'started_at'} > 0;
	$task->{'landed_at'} = int($finished);
	$task->{'wait_s'} = int($wait);
	my $land_s = int($finished) - int($t->{'started_at'} // $finished);
	$task->{'land_s'} = $land_s if $land_s >= 0;
	my $origin = exists $task->{'original_at'} ? $task->{'original_at'} : $task->{'claim_started'};
	$task->{'wall_s'} = int($finished) - int($origin)
		if defined $origin && !ref $origin && "$origin" =~ /^\d+$/ && int($finished) >= int($origin);
	$task->{'claim_wall_s'} = int($finished) - int($task->{'claim_started'})
		if defined $task->{'claim_started'} && !ref $task->{'claim_started'}
			&& "$task->{'claim_started'}" =~ /^\d+$/ && int($finished) >= int($task->{'claim_started'});
	$t->{'task'} = $task;
	LandQueue::write_ticket($dir, $t);
	# Stamp the worktree while the ticket still names it: the sweep trusts the
	# stamp as proof the task is finished. The branch commit is the ticket's
	# sha (the rebased tip on the trunk is a different hash), so the stamp
	# names both: the sweep matches the branch head and checks the landed tip.
	if (defined $t->{'worktree'} && length $t->{'worktree'}) {
		LandQueue::write_landed_marker($t->{'worktree'},
			version => $version, subject => $subject,
			sha => $t->{'sha'}, landed_sha => $tip,
			trunk => $opt{'trunk'}, landed_at => $finished,
			task => $t->{'task'});
	}
	LandQueue::event($dir, {
		event => 'landed', id => $t->{'id'}, branch => $t->{'branch'},
		version => $version, wait_s => $wait,
		land_s => $finished - ($t->{'started_at'} // $finished),
		task => $t->{'task'},
	});
}

sub refuse_ticket {
	my ($dir, $t, $class, $why, $excerpt, $extra) = @_;
	$t->{'state'}       = ($class eq 'stale') ? 'superseded' : 'refused';
	$t->{'pid'}         = 0;
	$t->{'finished_at'} = time;
	my %result = (code => 1, reason_class => $class, message => $why // '');
	if (defined $excerpt && length $excerpt) {
		$excerpt = substr($excerpt, 0, 4000);
		$result{'excerpt'} = $excerpt;
	}
	$t->{'result'} = \%result;
	LandQueue::write_ticket($dir, $t);
	my %event = (
		event => $t->{'state'}, id => $t->{'id'}, branch => $t->{'branch'},
		reason_class => $class,
	);
	$event{'excerpt'} = $excerpt if defined $excerpt && length $excerpt;
	LandQueue::event($dir, \%event);
	logit("refused $t->{'branch'} ($class): $why");
	# Remember suite refusals by fingerprint. The first refusal of a new
	# fingerprint broadcasts as before; the second escalates the trunk
	# blocker and broadcasts that once, with what a fix must touch; repeats
	# after that stay in the ledger and the log, not in every agent's inbox
	# for the same red trunk.
	my $triage;
	if (($class // '') eq 'suite') {
		my (undef, $info) = LandQueue::refusal_fingerprint($class, $why, $excerpt);
		my @paths = (@{ $info->{'paths'} },
			map { LandQueue::tests_for_paths($root, $_) } @{ $info->{'failing_tests'} });
		$triage = LandQueue::triage_record_refusal($dir,
			ticket => $t, class => $class, why => $why, excerpt => $excerpt,
			trunk_sha => (ref $extra eq 'HASH' ? $extra->{'trunk_sha'} : undef),
			paths => \@paths);
		if ($triage) {
			$t->{'result'}{'fingerprint'} = $triage->{'fingerprint'};
			$t->{'result'}{'triage_count'} = $triage->{'count'};
			LandQueue::write_ticket($dir, $t);
			LandQueue::event($dir, {
				event => 'triage_refusal', id => $t->{'id'}, branch => $t->{'branch'},
				fingerprint => $triage->{'fingerprint'}, count => $triage->{'count'},
				newly_escalated => $triage->{'newly_escalated'} ? 1 : 0,
			});
			logit("triage: $triage->{'fingerprint'} count $triage->{'count'}"
				. ($triage->{'newly_escalated'} ? ' (new trunk blocker)' : ''));
		}
	}
	if ($triage && $triage->{'newly_escalated'}) {
		broadcast_blocker($triage->{'record'});
	}
	elsif ($triage && $triage->{'seen_before'}) {
		logit("triage: duplicate trunk-blocker refusal for $t->{'branch'}; broadcast suppressed");
	}
	else {
		broadcast_refusal($t, $class, $why);
	}
	# A ticket with nothing left to land is already on the trunk, so its
	# worktree's claim goes too; a real refusal keeps the claim for the fix.
	release_ticket_claim($t, 'already on the trunk') if ($class // '') eq 'nothing';
}

# Tell every other running agent a landing was refused and why with an
# emergency note on the claim board, so they see the branch, class and reason
# on their next tool result before they land. Stale and already-merged tickets
# need no fix and are not broadcast; a failed notice never fails the refusal.
sub broadcast_refusal {
	my ($t, $class, $why) = @_;
	return if ($class // '') eq 'stale' || ($class // '') eq 'nothing';
	my $branch = defined $t->{'branch'} && length $t->{'branch'} ? $t->{'branch'}
		: (defined $t->{'id'} && length $t->{'id'} ? $t->{'id'} : 'branch');
	my $reason = defined $why ? "$why" : '';
	$reason =~ s/\s+/ /g;
	$reason =~ s/^\s+|\s+$//g;
	$reason = 'no reason recorded' unless length $reason;
	$reason = substr($reason, 0, 800) . '...' if length $reason > 800;
	my $text = "landing refused for $branch ($class): $reason - fix needed before landing";
	my $ok = LandQueue::broadcast_emergency($root, 'land_coordinator', $text);
	logit("emergency broadcast failed for $branch ($class)") unless $ok;
	return;
}

# The second refusal of one fingerprint is not another bad branch: say the
# trunk is blocked, name what a fix must touch, and tell every agent the
# queue now parks behind that fix instead of refusing against it. Once per
# escalation - refuse_ticket suppresses repeats.
sub broadcast_blocker {
	my ($rec) = @_;
	return unless ref $rec eq 'HASH';
	my @branches = sort keys %{ $rec->{'branches'} || {} };
	my @shown = @branches > 5 ? (@branches[0 .. 3], '...') : @branches;
	my @paths = @{ $rec->{'paths'} || [] };
	@paths = @paths[0 .. 7] if @paths > 8;
	my $test = ($rec->{'failing_tests'} || [])->[0] // '';
	my $text = 'TRUNK BLOCKER triaged: ' . ($rec->{'fingerprint'} // 'blocker')
		. ' has refused ' . ($rec->{'count'} // 0) . ' landing(s)'
		. (@shown ? ' (' . join(', ', @shown) . ')' : '')
		. '; the landing queue parks behind its fix instead of refusing more tickets against a red trunk.'
		. (@paths ? ' A fix touches: ' . join(', ', @paths) . '.' : '')
		. (length $test
			? " Enqueue the fix with: land_enqueue --priority blocker --fixes-test $test"
			: '');
	my $ok = LandQueue::broadcast_emergency($root, 'land_coordinator', $text);
	logit('emergency broadcast failed for trunk blocker') unless $ok;
	return;
}

# A landed ticket completes the claim-board jobs its branch marked (the
# `Jawn-Job:` trailer on its commits plus any enqueue --job). The board is
# shared in the git common dir and scripts/agent_jobs.pl is its only writer, so
# the completion goes through that script; the result rides on the landed ticket
# and a job that was deleted or not found never fails the landing. A ticket with
# no job marked (a partial branch) completes nothing.
sub complete_ticket_jobs {
	my ($dir, $root, $t) = @_;
	my @jobs = LandQueue::parse_job_ids(@{ $t->{'jobs'} || [] });
	return unless @jobs;
	my $results = LandQueue::complete_jobs($root, \@jobs, agent => 'land');
	my @done = grep { $_->{'ok'} } @$results;
	my @miss = grep { !$_->{'ok'} } @$results;
	logit('completed job(s) ' . join(', ', map { $_->{'id'} } @done)
		. " for ticket $t->{'id'}") if @done;
	for my $m (@miss) {
		logit('could not complete job ' . $m->{'id'} . " for ticket $t->{'id'}: " . ($m->{'message'} // ''));
	}
	$t->{'result'}{'jobs'} = $results if ref $t->{'result'} eq 'HASH';
	LandQueue::write_ticket($dir, $t);
	return;
}

# A landed ticket releases its local worktree's claim (the board is shared in
# the git common dir): the agent's ticketed work is on the trunk. A continuing
# thread re-claims from the same worktree; a remote ticket carries no worktree
# path and the worker releases its own claim.
sub release_ticket_claim {
	my ($t, $why) = @_;
	my $wt = $t->{'worktree'} // '';
	return unless length $wt;
	my @released = LandQueue::release_worktree_claim($common, $wt);
	return unless @released;
	logit('released claim ' . join(', ', @released) . " for ticket $t->{'id'}"
		. (defined $why && length $why ? " ($why)" : ''));
	return;
}

sub requeue {
	my ($dir, $tickets, $delay) = @_;
	my $at = int(time) + $delay;
	for my $t (@$tickets) {
		next unless ($t->{'state'} // '') eq 'running';
		$t->{'state'}      = 'queued';
		$t->{'pid'}        = 0;
		$t->{'started_at'} = 0;
		$t->{'result'}     = {};
		$t->{'not_before'} = $at;
		LandQueue::write_ticket($dir, $t);
	}
}

# --- the checkout and the master -------------------------------------------

sub primary_checkout {
	my ($root) = @_;
	my (undef, $out) = git_in($root, 'worktree', 'list', '--porcelain');
	my ($p) = ($out // '') =~ /^worktree\s+(.+)$/m;
	return defined $p ? $p : $root;
}

sub apply_primary {
	my ($primary, $trunk) = @_;
	$trunk = 'main' unless defined $trunk && length $trunk;
	my ($frc, $fout) = git_in($primary, 'fetch', 'origin', '--quiet');
	return (0, "fetch failed: $fout") if $frc != 0;
	my (undef, $dirty) = git_in($primary, 'status', '--porcelain', '--untracked-files=no');
	return (0, "the primary checkout has uncommitted changes:\n$dirty") if length $dirty;
	my ($mrc, $mout) = git_in($primary, 'merge', '--ff-only', "origin/$trunk");
	return (0, "fast-forward failed: $mout") if $mrc != 0;
	return (1, '');
}

sub restart_once {
	my ($primary, $version, $subject) = @_;
	my $script = "$primary/scripts/restart.pl";
	return (1, '') unless -f $script;
	my $reason = "v$version - $subject";
	my ($rc, $out) = LandQueue::run_cmd($^X, $script, '--reason', $reason);
	return (1, '') if $rc == 0;
	return (0, $out) unless $out =~ /already pending|busy/i;

	my $deadline = time + 180;
	while (time < $deadline) {
		my ($src, $sout) = LandQueue::run_cmd($^X, $script, '--status', '--json');
		if ($src == 0) {
			my $reply = eval { JSON::PP->new->decode($sout) };
			if (ref $reply eq 'HASH' && !$reply->{'pending'}) {
				return (1, '') if version_ge($reply->{'version'}, $version);
				last;
			}
		}
		sleep 2;
	}
	my ($rrc, $rout) = LandQueue::run_cmd($^X, $script, '--reason', $reason);
	return ($rrc == 0 ? (1, '') : (0, $rout));
}

sub version_ge {
	my ($a, $b) = @_;
	my @a = (($a // '') =~ /^v?(\d+)\.(\d+)\.(\d+)/) ? ($1, $2, $3) : (0, 0, 0);
	my @b = (($b // '') =~ /^v?(\d+)\.(\d+)\.(\d+)/) ? ($1, $2, $3) : (0, 0, 0);
	for my $i (0 .. 2) {
		return 1 if $a[$i] > $b[$i];
		return 0 if $a[$i] < $b[$i];
	}
	return 1;
}

# --- locks and small helpers ------------------------------------------------

sub land_lock {
	my ($common, $wait) = @_;
	my $path = "$common/jawnos-land.lock";
	open(my $fh, '>>', $path) or do {
		logit("cannot open $path: $!");
		return undef;
	};
	$fh->autoflush(1);
	my $deadline = time + $wait;
	while (!flock($fh, LOCK_EX | LOCK_NB)) {
		if (time >= $deadline) {
			close $fh;
			return undef;
		}
		sleep 1;
	}
	seek($fh, 0, 0);
	truncate($fh, 0);
	print $fh "$$ coordinator\n";
	return $fh;
}

sub release {
	my ($fh) = @_;
	return unless $fh;
	flock($fh, LOCK_UN);
	close $fh;
}

sub cleanup_train {
	my ($root, $tmp, $parent) = @_;
	my ($rc) = git_in($root, 'worktree', 'remove', '--force', $tmp);
	git_in($root, 'worktree', 'prune') if $rc != 0;
	rmtree($parent) if defined $parent && -d $parent;
}

sub git_in {
	my ($dir, @args) = @_;
	return LandQueue::run_cmd('git', '-C', $dir, @args);
}

# A push's first non-empty line names the failure; the whole output goes to the
# ticket excerpt, not the event.
sub push_message {
	my ($out) = @_;
	my @lines = grep { /\S/ } split /\n/, ($out // '');
	my $msg = @lines ? $lines[0] : 'the push was refused';
	$msg =~ s/^\s+//;
	$msg =~ s/\s+$//;
	$msg = substr($msg, 0, 300) . '...' if length $msg > 300;
	return $msg;
}

sub logit {
	print STDERR 'land_coordinator: ', join('', @_), "\n";
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
land_coordinator.pl - drain the landing queue in waves
  perl scripts/land_coordinator.pl [--train-size 1] [--jobs N] [--once]
                                   [--suite-retries 1] [--suite-scope auto|full]
                                   [--suite-timeout 600]
                                   [--coalesce 10] [--coalesce-quiet 2]
                                   [--no-reuse-tested-tree]
                                   [--no-restart] [--no-apply]
                                   [--promote-now] [--trunk main] [--wait 0]
                                   [--dry-run]
  Run it from the primary checkout. One instance per repository.
  --suite-scope auto picks the tests that claim the wave's files; full runs
  every test. --suite-timeout N caps the wave's suite at N seconds (default
  600; 0 disables): a stuck suite is killed and the wave refused as timeout,
  without a retry, so the queue drains again. --coalesce N caps the settle wait before each wave;
  --coalesce-quiet N is the quiet window (default 2), so a lone ticket
  waits about N seconds and a burst waits for its last arrival (0 disables the
  wait). --no-reuse-tested-tree makes a moved trunk re-run the wave's suite
  even when its new commits miss every tested path. --promote-now moves the
  tested wave to testing when a drain lands (the testing timer is the safety
  net; the release timer and
  land_promote.pl --once --trunk testing --main main are the ways to move main).
  --jobs defaults to the box's lander budget from scripts/test_budget.pl.
USAGE
	exit $code;
}
