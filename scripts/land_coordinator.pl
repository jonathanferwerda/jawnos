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
# oldest tickets, rebases each branch onto the growing tip, bumps VERSION per
# branch, regenerates the generated indexes once at the tip, then runs the tests
# that claim the wave's files (the full suite when a path is unclaimed) ONCE on
# the integrated tree, pushes that tree atomically and restarts once. A wave
# that is red is retried once, then split into single-ticket waves so one bad
# branch cannot hold the rest. `--suite-scope full` makes every wave pay for the
# whole suite; the promotion to main runs it in any case.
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
use File::Path qw(make_path rmtree);
use File::Temp qw(tempdir tempfile);
use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Time::HiRes qw(time);

require "$FindBin::Bin/land_lib.pl";

my %opt = (
	'trunk'         => 'main',
	'train_size'    => 1,
	'jobs'          => LandQueue::suite_jobs(),
	'suite_retries' => 1,
	'suite_scope'   => 'auto',
	'coalesce'      => 10,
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
	'coalesce=s'    => \$opt{'coalesce'},
	'no-restart'     => sub { $opt{'restart'} = 0 },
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
usage(2) unless $opt{'coalesce'} =~ /^\d+$/;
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

my $split_left = 0;
my $coalesced = 0;
my $waves = 0;
my $landed = 0;
while (1) {
	my $wave = select_wave($root, $dir, $split_left ? 1 : $opt{'train_size'});
	last unless @$wave;

	if ($opt{'dry_run'}) {
		logit('would land: ' . join(', ', map { $_->{'id'} . ' ' . $_->{'branch'} } @$wave));
		last;
	}

	# Agents enqueue in bursts; a short, one-time pause lets the tickets that are
	# a second apart share one suite instead of each paying for its own.
	if (!$coalesced && $opt{'coalesce'} > 0) {
		$coalesced = 1;
		logit("waiting up to $opt{'coalesce'} s for near-simultaneous enqueues to join the wave");
		sleep($opt{'coalesce'});
		$wave = select_wave($root, $dir, $split_left ? 1 : $opt{'train_size'});
		last unless @$wave;
	}
	$coalesced = 1;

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
	} @{ LandQueue::tickets($dir) };

	my @pick;
	my $hot = 0;
	for my $t (@queued) {
		last if @pick >= $size;
		if (LandQueue::is_hot_ticket($root, $t)) {
			next if $hot;
			$hot = 1;
		}
		push @pick, $t;
	}
	return \@pick;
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
		$t->{'state'}      = 'running';
		$t->{'pid'}        = $$;
		$t->{'started_at'} = $now;
		$t->{'attempts'}   = ($t->{'attempts'} // 0) + 1;
		LandQueue::write_ticket($dir, $t);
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
	# that claim those files. It fails safe (an unclaimed path means the full
	# suite), and the release promotion still runs everything on main, so a fast
	# working gate cannot become the only gate on a release.
	my ($scope, $scoped) = suite_scope($tmp, \@scope_paths, $opt);
	my $scope_note = $scope eq 'full' ? "the wave's suite is the full suite"
		: $scope eq 'none' ? 'no test observes this wave; the suite is skipped'
		: 'the wave\'s suite is scoped to ' . scalar(@$scoped) . ' test(s)';
	logit($scope_note) if $scope ne 'full' || !$opt->{'apply'};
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

	my ($sok, $sout);
	# The eval is only there to clear the lease: a die in the suite must not
	# leave iterate suites waiting on a coordinator that is gone.
	my $suite_ran = eval {
		($sok, $sout) = run_suite($root, $tmp, $opt->{'jobs'}, $scoped);
		if (!$sok) {
			# Name the files first: a targeted retry is both cheaper and the
			# honest test of whether the box was busy or the tree is broken.
			@failed = LandQueue::suite_failed_tests($sout);
			if ($opt->{'suite_retries'} > 0) {
				if (@failed) {
					logit('retrying only ' . scalar(@failed) . ' failed test(s)');
					my ($rok, $rout) = run_suite($root, $tmp, $opt->{'jobs'}, \@failed);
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
						($sok, $sout) = run_suite($root, $tmp, $opt->{'jobs'}, $scoped);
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
				suite_class => $suite_class, failed_tests => \@failed_record,
			});
			logit("the integrated suite is red; splitting the wave and retrying one branch at a time");
			return { result => 'red' };
		}
		for my $i (@integrated) {
			refuse_ticket($dir, $i->{'ticket'}, 'suite', $tail, $sout);
		}
		cleanup_train($root, $tmp, $parent);
		release($lock);
		LandQueue::event($dir, {
			event => 'wave', size => 1,
			tickets => [ map { $_->{'id'} } @$wave ],
			integrate_ms => $integrate_ms, suite_ms => $suite_ms,
			jobs => $opt->{'jobs'}, suite => $scope, result => 'red', retries => $attempts,
			suite_class => $suite_class, failed_tests => \@failed_record,
		});
		return { result => 'red' };
	}

	local $ENV{'JAWNOS_SUITE_ALREADY_RUN'} = 1;
	my ($prc, $pout) = git_in($tmp, 'push', 'origin', "HEAD:refs/heads/$opt->{'trunk'}");
	if ($prc != 0) {
		my $class = LandQueue::push_failure_class($pout);
		my $msg   = push_message($pout);
		my $emit = sub {
			LandQueue::event($dir, {
				event => 'wave', size => scalar(@$wave),
				tickets => [ map { $_->{'id'} } @$wave ],
				integrate_ms => $integrate_ms, suite_ms => $suite_ms,
				jobs => $opt->{'jobs'}, suite => $scope, result => 'push_rejected',
				push_class => $class, push_message => $msg, retries => $attempts,
				suite_class => $suite_class, failed_tests => \@failed_record,
			});
		};

		if ($class eq 'trunk') {
			# The trunk moved under us: a short retry re-fetches and re-integrates.
			# Two retries per wave, then the tickets are refused as blocked so a
			# continually moving trunk cannot spin the drain.
			my $tries = 0;
			for my $t (@$wave) {
				$tries = $t->{'push_retries'} // 0 if ($t->{'push_retries'} // 0) > $tries;
			}
			if ($tries >= 2) {
				for my $i (@integrated) {
					refuse_ticket($dir, $i->{'ticket'}, 'blocked',
						"the trunk kept moving during the push ($msg); enqueue again", $pout);
				}
				cleanup_train($root, $tmp, $parent);
				release($lock);
				$emit->();
				logit('the trunk moved through two retries; the tickets were refused as blocked');
				return { result => 'push_rejected', stop => 0 };
			}
			for my $t (@$wave) {
				next unless ($t->{'state'} // '') eq 'running';
				$t->{'push_retries'} = ($t->{'push_retries'} // 0) + 1;
				LandQueue::write_ticket($dir, $t);
			}
			requeue($dir, $wave, 10);
			cleanup_train($root, $tmp, $parent);
			release($lock);
			$emit->();
			logit("the trunk moved under the wave; requeued for a short retry: $msg");
			return { result => 'retry', stop => 0, delay => 10 };
		}

		if ($class eq 'network') {
			# Back off 30 s, then 60 s; the third failure is refused as blocked.
			my $tries = 0;
			for my $t (@$wave) {
				$tries = $t->{'attempts'} // 0 if ($t->{'attempts'} // 0) > $tries;
			}
			if ($tries >= 3) {
				for my $i (@integrated) {
					refuse_ticket($dir, $i->{'ticket'}, 'blocked',
						"the push kept failing on the network after $tries attempts ($msg)", $pout);
				}
				cleanup_train($root, $tmp, $parent);
				release($lock);
				$emit->();
				logit("the network push failed $tries times; the tickets were refused as blocked");
				return { result => 'push_rejected', stop => 0 };
			}
			my $delay = $tries >= 2 ? 60 : 30;
			requeue($dir, $wave, $delay);
			cleanup_train($root, $tmp, $parent);
			release($lock);
			$emit->();
			logit("the push hit a network failure; requeued in ${delay}s: $msg");
			return { result => 'retry', stop => 0, delay => $delay };
		}

		# guard or other: deterministic. Refusing every integrated ticket and
		# continuing keeps one broken guard from holding the queue 379 times.
		for my $i (@integrated) {
			refuse_ticket($dir, $i->{'ticket'}, 'guard', $msg, $pout);
		}
		cleanup_train($root, $tmp, $parent);
		release($lock);
		$emit->();
		logit("the push guard refused the wave; the tickets are refused and the drain continues: $msg");
		return { result => 'push_rejected', stop => 0 };
	}

	my $finished = time;
	my (undef, $tested) = git_in($tmp, 'rev-parse', 'HEAD');
	# The wave gate is the non-nightly suite; the promoter must not trust this
	# record as a release gate (it runs --nightly itself).
	LandQueue::tested_write($dir, $tested,
		trunk => $opt->{'trunk'}, size => scalar(@integrated), scope => $scope,
		nightly => 0);
	for my $i (@integrated) {
		my $t = $i->{'ticket'};
		my $wait = ($t->{'started_at'} // $finished) - ($t->{'submitted_at'} // $finished);
		mark_landed($dir, $t, $i->{'version'}, $i->{'subject'}, $i->{'tip'}, $wait, $finished);
		git_in($root, 'push', 'origin', '--delete', $t->{'branch'});
	}

	cleanup_train($root, $tmp, $parent);

	# A working-trunk coordinator must not move the primary checkout: the app
	# follows main, and only the promotion job moves it. --no-apply is that mode.
	my ($applied, $apply_why) = $opt->{'apply'} ? apply_primary($primary, $opt->{'trunk'}) : (1, '');
	my $restart = 'skipped';
	my $last = $integrated[-1];
	if ($opt->{'apply'} && $applied && $opt->{'restart'}) {
		my ($ok, $why) = restart_once($primary, $last->{'version'}, $last->{'subject'});
		$restart = $ok ? 'ok' : 'failed';
		logit("the restart failed: $why") if !$ok;
	}
	elsif ($opt->{'apply'} && !$applied) {
		logit("landed, but the primary checkout did not take it: $apply_why");
	}

	release($lock);
	LandQueue::event($dir, {
		event => 'wave', size => scalar(@integrated),
		tickets => [ map { $_->{'ticket'}{'id'} } @integrated ],
		integrate_ms => $integrate_ms, suite_ms => $suite_ms,
		jobs => $opt->{'jobs'}, suite => $scope, result => 'landed', retries => $attempts,
		suite_class => $suite_class, failed_tests => \@failed_record,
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
		logit("promote now: $script is missing; the promoter timer will get it");
		return;
	}
	my ($rc, $out) = LandQueue::run_cmd($^X, $script, '--once', '--jobs', $opt->{'jobs'});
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
		if (@unmerged && !grep { !LandQueue::is_generated_path($_) } @unmerged) {
			# VERSION, the changelog and the regenerated index/protocols belong to
			# the train. Keep its copy; the bump, the changelog append and
			# regenerate() below write the branch's meaning back at the tip.
			git_in($tmp, 'checkout', '--ours', '--', @unmerged);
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
			. 'rebase it onto the new trunk and enqueue again');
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

sub run_suite {
	my ($root, $tmp, $jobs, $tests) = @_;
	# An empty list is a real answer (no test observes this wave), not "run
	# everything": run_tests.pl with no arguments boots the whole suite.
	return (1, '') if defined $tests && !@$tests;
	my @args = defined $tests ? @$tests : ();
	# A landing is what the agents are waiting on, so ask the runner for the
	# reserved land role and leave the children at the caller's priority.
	local $ENV{'JAWNOS_TEST_ROLE'} = 'land';
	my @role = LandQueue::suite_role_args("$tmp/scripts/run_tests.pl");
	my ($rc, $out) = LandQueue::run_in($tmp, $^X, "$tmp/scripts/run_tests.pl",
		'--jobs', $jobs, '--nice', '0', @role, @args);
	return ($rc == 0, $out);
}

# Which tests observe this wave. The tickets name the files they changed; the
# picker maps them to the tests that claim those files (its own fail-safe: an
# unclaimed path means the full suite). Returns (scope, tests): 'full' with
# undef, 'none' with [], or 'paths' with the list. No picker, a bad answer or a
# change under t/lib all mean full.
sub suite_scope {
	my ($tmp, $paths, $opt) = @_;
	return ('full', undef) if ($opt->{'suite_scope'} // 'auto') eq 'full';
	my %seen;
	my @files = grep { length && !$seen{$_}++ } @$paths;
	return ('full', undef) unless @files;
	return ('full', undef) unless -f "$tmp/scripts/tests_for.pl";
	my ($rc, $out) = LandQueue::run_in($tmp, $^X, "$tmp/scripts/tests_for.pl",
		'--files', @files, '--json');
	my ($line) = ($out // '') =~ /(\{[^\n]*\})/;
	my $sel = $line ? eval { JSON::PP->new->decode($line) } : undef;
	return ('full', undef) unless $rc == 0 && ref $sel eq 'HASH';
	return ('full', undef) if $sel->{'full'};
	my @tests = @{ $sel->{'tests'} || [] };
	return ('none', []) unless @tests;
	return ('paths', \@tests);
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
	LandQueue::write_ticket($dir, $t);
	LandQueue::event($dir, {
		event => 'landed', id => $t->{'id'}, branch => $t->{'branch'},
		version => $version, wait_s => $wait,
		land_s => $finished - ($t->{'started_at'} // $finished),
	});
}

sub refuse_ticket {
	my ($dir, $t, $class, $why, $excerpt) = @_;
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
}

sub requeue {
	my ($dir, $tickets, $delay) = @_;
	my $at = int(time) + $delay;
	for my $t (@$tickets) {
		next unless ($t->{'state'} // '') eq 'running';
		$t->{'state'}      = 'queued';
		$t->{'pid'}        = 0;
		$t->{'started_at'} = 0;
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
                                   [--coalesce 10] [--no-restart] [--no-apply]
                                   [--promote-now] [--trunk main] [--wait 0]
                                   [--dry-run]
  Run it from the primary checkout. One instance per repository.
  --suite-scope auto picks the tests that claim the wave's files; full runs
  every test. --coalesce waits up to N seconds once before the first wave so
  near-simultaneous enqueues share a suite (0 disables). --promote-now promotes
  when a drain lands (the release timer and land_promote.pl --once are the other
  ways to move main). --jobs defaults to the box's lander budget from
  scripts/test_budget.pl.
USAGE
	exit $code;
}
