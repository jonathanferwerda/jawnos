#!/usr/bin/perl

# Put one committed branch in the landing queue.
#
#   perl scripts/land_enqueue.pl
#   perl scripts/land_enqueue.pl --branch agent/pen --reason "the pen fix"
#   perl scripts/land_enqueue.pl --authority dev
#   perl scripts/land_enqueue.pl --json
#   perl scripts/land_enqueue.pl --wait --timeout 300
#
# Run this from the worktree whose branch you want landed. It validates the
# branch, backs it up to origin (so the queue can lose nothing), and writes a
# ticket. With --authority the ticket is written by the authority's copy of this
# script instead, over ssh: the worker pushes the branch, the authority owns the
# queue and the trunk. A local authority is just the primary's copy, no sshd.
#
# The coordinator (scripts/land_coordinator.pl) drains the queue; this script
# never pushes the trunk and never restarts. A ticket is a snapshot of the
# committed sha. Re-running it for the same branch updates that snapshot and
# keeps the queue position. A branch already running is refused, not queued
# twice.
#
# After the ticket is written this nudges the installed coordinator unit
# (sudo -n systemctl --no-block start) so the first wave starts now rather
# than at the next timer tick; the timer stays the safety net. --no-kick (or
# JAWNOS_LAND_NO_KICK=1) leaves it to the timer.
#
# Agents queue to the working branch: pass --trunk working. The default is main
# for the owner's emergency and the tests.
#
# --wait asks for the verdict in this turn: it waits for the ticket to land or be
# refused, or for --timeout seconds to pass (default 300). The exit is then 0
# landed, 1 refused and 2 no verdict. Without --wait the exit is 0 once the
# ticket exists; read the verdict later with land_status.pl --branch.
#
# --job JOB_ID marks the claim-board job (scripts/agent_jobs.pl) this branch
# completes, so the coordinator completes it when the ticket lands. A commit can
# mark the same job itself with a `Jawn-Job: 00000042` trailer; the ticket
# carries the union of both. A partial branch passes neither and completes no
# job when it lands.
#
# --allow-dirty records on the ticket that the primary checkout's uncommitted
# work must not block this landing: it sets JAWNOS_ALLOW_DIRTY_PRIMARY=1 for
# this process (and forwards the flag to a remote authority), and the
# coordinator then lands the ticket on the trunk but skips fast-forwarding
# the primary, leaving its uncommitted work for promotion to meet later. It
# is how a sandboxed agent - no terminal to export the env var in - lands a
# thread whose person turned on auto-approve.
#
# Triage: --priority blocker (or urgent) and --fixes-test TEST (repeated)
# declare this ticket the fix for a trunk blocker the coordinator has
# triaged (land_status --triage). A declared blocker fix for an escalated
# blocker lands alone, ahead of FIFO; urgent jumps ordinary tickets.
# Naming a --fixes-test implies --priority blocker. The coordinator also
# auto-detects an undeclared fix from its diff, so the flags are the
# explicit way to claim the jump, not the only way to get it.

use strict;
use warnings;

# The wait prints its verdict after the queued line; do not let a pipe reorder them.
$| = 1;

use Cwd qw(abs_path);
use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Sys::Hostname qw(hostname);

require "$FindBin::Bin/land_lib.pl";

my %opt = (
	'trunk'          => 'main',
	'max_queue'      => 12,
	'timeout'        => 300,
	'authority_port' => 8022,
	'authority_root' => '$HOME/jawnos',
);
GetOptions(
	'branch=s'       => \$opt{'branch'},
	'reason=s'       => \$opt{'reason'},
	'agent=s'        => \$opt{'agent'},
	'trunk=s'        => \$opt{'trunk'},
	'max-queue=s'    => \$opt{'max_queue'},
	'authority=s'    => \$opt{'authority'},
	'authority-root=s' => \$opt{'authority_root'},
	'authority-port=s' => \$opt{'authority_port'},
	'remote'         => \$opt{'remote'},
	'sha=s'          => \$opt{'sha'},
	'box=s'          => \$opt{'box'},
	'json'           => \$opt{'json'},
	'wait'           => \$opt{'wait'},
	'timeout=s'      => \$opt{'timeout'},
	'no-kick'        => \$opt{'no_kick'},
	'no-preflight'   => \$opt{'no_preflight'},
	'allow-dirty'    => \$opt{'allow_dirty'},
	'priority=s'     => \$opt{'priority'},
	'fixes-test=s@'  => \$opt{'fixes_test'},
	'job=s@'         => \$opt{'job'},
	'task-scope=s'   => \$opt{'task_scope'},
	'task-original=s' => \$opt{'task_original'},
	'task-survey-turns=s' => \$opt{'task_survey_turns'},
	'task-survey-minutes=s' => \$opt{'task_survey_minutes'},
	'task-survey-topups=s' => \$opt{'task_survey_topups'},
	'task-intent=s'  => \$opt{'task_intent'},
	'task-model=s'   => \$opt{'task_model'},
	'task-provider=s' => \$opt{'task_provider'},
	'task-tokens-in=s' => \$opt{'task_tokens_in'},
	'task-tokens-out=s' => \$opt{'task_tokens_out'},
	'task-tokens-cached=s' => \$opt{'task_tokens_cached'},
	'task-model-ms=s' => \$opt{'task_model_ms'},
	'task-json=s'    => \$opt{'task_json'},
	'help'           => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) unless $opt{'max_queue'} =~ /^\d+$/ && $opt{'max_queue'} > 0;
usage(2) unless $opt{'authority_port'} =~ /^\d+$/;
usage(2) unless $opt{'timeout'} =~ /^\d+$/ && $opt{'timeout'} > 0;
finish(2, 'usage', '--wait and --json cannot be combined; wait without --json, '
	. 'or read the verdict with land_status.pl --json')
	if $opt{'wait'} && $opt{'json'};
for my $job (@{ $opt{'job'} || [] }) {
	finish(2, 'usage', "--job '$job' is not a claim-board job id")
		unless defined $job && $job =~ /^\d+$/;
}
if (defined $opt{'priority'} && length $opt{'priority'}) {
	finish(2, 'usage', '--priority must be normal, urgent or blocker')
		unless $opt{'priority'} =~ /^(?:normal|urgent|blocker)$/;
}
for my $ft (@{ $opt{'fixes_test'} || [] }) {
	finish(2, 'usage', "--fixes-test '$ft' is not a test path like t/217-cursor-sets.t")
		unless defined $ft && $ft =~ m{^t/[A-Za-z0-9_.\-]+\.t$};
}
# Naming the test a ticket fixes is claiming blocker priority for it.
if (@{ $opt{'fixes_test'} || [] } && !defined $opt{'priority'}) {
	$opt{'priority'} = 'blocker';
}
validate_task_opts();

# The flag is the env var, set here so a caller with no terminal to export it
# in (a sandboxed coding agent) gets the same deliberate escape the hook
# names, recorded on the ticket for the coordinator's apply step.
$ENV{'JAWNOS_ALLOW_DIRTY_PRIMARY'} = 1 if $opt{'allow_dirty'};

# The authority's own half: the worker has already pushed, so there is no local
# branch to inspect and no primary-checkout rule. Keep the same validation the
# local path uses where it can, and add the two things only the authority can
# see: the commit's identity and that origin really has that sha.
if ($opt{'remote'}) {
	remote_enqueue();
	exit 0;
}

my ($branch, $remote, $primary) = local_enqueue();
exit wait_for_verdict($branch, $remote, $primary) if $opt{'wait'};
exit 0;

sub repo_or_finish {
	my ($root, $common) = eval { LandQueue::repo() };
	if (!$root) {
		my $why = $@ || 'not inside a git worktree';
		$why =~ s/\s+$//;
		finish(1, 'not_repo', $why);
	}
	return ($root, $common, LandQueue::primary_checkout($root));
}

# Refuse, before a ticket is written, a branch that needs a rebase: one that
# carries merge commits or whose merge conflicts with the trunk on a real file.
# The lander would refuse the same branch later with the `rebase` class, after
# the agent waited out a queue slot. The answer is the coordinator's own
# LandQueue::prescan_ticket, computed from the two commit ids alone, so the
# agent rebases its own worktree (git fetch origin && git rebase origin/<trunk>,
# or perl scripts/coding_rebase.pl for the Coding agent), resolves the conflict,
# and enqueues again. A branch that merges cleanly stays queued: the lander
# rebases it, and the confirmation warns how far behind it was. The generated
# files are excluded from the conflict test: the lander owns VERSION, the
# changelog, the coding-night index and its protocol doc, and rebases/regenerates
# them itself.
sub preflight {
	my ($root, $sha) = @_;
	return if $opt{'no_preflight'};
	my $trunk = "origin/$opt{'trunk'}";

	my (undef, $behind) = LandQueue::run_cmd('git', '-C', $root, 'rev-list', '--count',
		"$sha..$trunk");
	print STDERR "land_enqueue: branch is $behind commit(s) behind $trunk; it merges cleanly, "
		. 'so the lander will rebase it (rebase it yourself first if you prefer: '
		. "git fetch origin && git rebase $trunk)\n"
		if ($behind // '') =~ /^\d+$/ && $behind > 0;

	# A branch that needs a rebase is the agent's to rebase, before it queues.
	# LandQueue::prescan_ticket is the coordinator's own answer (merge commits,
	# or a conflict on any path that is not generated or a shared doc) from the
	# commit ids alone, so the ticket the queue would refuse later with `rebase`
	# is never written, and the agent rebases its worktree and enqueues again.
	# Asked before the gates: they judge the range this rebase rewrites.
	my ($ok, $class, $why, $conflicts) = LandQueue::prescan_ticket($root, { sha => $sha }, $trunk);
	finish(1, 'rebase', $why) if !$ok && $class eq 'rebase' && length $why;

	# A branch that merges cleanly stays queued; only note that the conflict
	# is confined to files the lander regenerates or union-merges itself.
	if ($ok && ref $conflicts eq 'ARRAY' && @{$conflicts}) {
		my @docs = grep { LandQueue::is_doc_path($_) } @{$conflicts};
		print STDERR 'land_enqueue: the merge conflicts only in generated files'
			. (@docs ? ' or shared docs' : '')
			. ' (' . join(', ', @{$conflicts})
			. "); the lander resolves/regenerates them\n";
	}

	# The docs gate: a changed source path that a tracked doc names needs one of
	# those docs updated in the same branch, or a one-line accepted reason in
	# scripts/docs_gate_accepted.json. Read docs from the branch tip so the
	# authority judges the pushed branch, not the primary checkout.
	my $docs_gate = "$root/scripts/docs_gate.pl";
	if (-f $docs_gate) {
		my ($gbrc, $gbase) = LandQueue::run_cmd('git', '-C', $root, 'merge-base',
			"origin/$opt{'trunk'}", $sha);
		if ($gbrc == 0 && defined $gbase && length $gbase) {
			my ($grc, $gout) = LandQueue::run_cmd($^X, $docs_gate,
				'--root', $root, '--range', "$gbase..$sha", '--rev', $sha);
			finish(1, 'docs', "the docs gate refused the branch:\n$gout") if $grc != 0;
		}
	}

	# The taste gate: a changed suggestion/autocomplete source must filter
	# private apps (jawn-oracle Tier A). Read files from the branch tip, like
	# the docs gate, so the authority judges the pushed branch.
	my $taste_gate = "$root/scripts/taste_gate.pl";
	if (-f $taste_gate) {
		my ($gbrc, $gbase) = LandQueue::run_cmd('git', '-C', $root, 'merge-base',
			"origin/$opt{'trunk'}", $sha);
		if ($gbrc == 0 && defined $gbase && length $gbase) {
			my ($grc, $gout) = LandQueue::run_cmd($^X, $taste_gate,
				'--root', $root, '--range', "$gbase..$sha", '--rev', $sha);
			finish(1, 'taste', "the taste gate refused the branch:\n$gout") if $grc != 0;
		}
	}

	# The charm gate: promoted source charm rules block new or changed flat and
	# corporate error copy; accepted legacy findings stay in the expiring
	# qa/ui/charm_baseline.json. Fast source check only: no browser/UI probe.
	my $charm_gate = "$root/scripts/charm_gate.pl";
	if (-f $charm_gate) {
		my ($gbrc, $gbase) = LandQueue::run_cmd('git', '-C', $root, 'merge-base',
			"origin/$opt{'trunk'}", $sha);
		if ($gbrc == 0 && defined $gbase && length $gbase) {
			my ($grc, $gout) = LandQueue::run_cmd($^X, $charm_gate,
				'--root', $root, '--range', "$gbase..$sha", '--rev', $sha);
			finish(1, 'charm', "the charm gate refused the branch:\n$gout") if $grc != 0;
		}
	}
}

sub local_enqueue {
	my ($root, $common, $primary) = repo_or_finish();

	if (abs_path($root) eq abs_path($primary)) {
		finish(1, 'primary', "this is the primary checkout at $primary; "
			. 'enqueue from the worktree whose branch you want landed');
	}

	my $branch = $opt{'branch'};
	if (!defined $branch || !length $branch) {
		my ($crc, $b) = LandQueue::run_cmd('git', '-C', $root, 'rev-parse', '--abbrev-ref', 'HEAD');
		finish(1, 'branch', "cannot read the current branch: $b") if $crc != 0;
		$branch = $b;
	}
	finish(1, 'trunk', "$branch is the trunk; enqueue a branch that is not $opt{'trunk'}")
		if $branch eq $opt{'trunk'};

	my ($vrc, $valid) = LandQueue::run_cmd('git', '-C', $root, 'check-ref-format', '--branch', $branch);
	finish(1, 'branch', "'$branch' is not a valid branch name") if $vrc != 0;

	my ($drc, $dirty) = LandQueue::run_cmd('git', '-C', $root, 'status', '--porcelain');
	finish(1, 'dirty', "the worktree has uncommitted work; commit it first:\n$dirty") if length $dirty;

	my ($src, $sha) = LandQueue::run_cmd('git', '-C', $root, 'rev-parse', '--verify', "refs/heads/$branch");
	finish(1, 'branch', "$branch has no commit: $sha") if $src != 0;

	my ($frc, $fetch) = LandQueue::run_cmd('git', '-C', $root, 'fetch', 'origin', '--quiet');
	finish(1, 'fetch', "git fetch failed: $fetch") if $frc != 0;

	my ($arc, $ancestor) = LandQueue::run_cmd('git', '-C', $root, 'merge-base', '--is-ancestor',
		$sha, "origin/$opt{'trunk'}");
	finish(1, 'nothing', "$branch is already merged into origin/$opt{'trunk'}") if $arc == 0;

	my (undef, $base) = LandQueue::run_cmd('git', '-C', $root, 'merge-base', "origin/$opt{'trunk'}", $sha);
	finish(1, 'branch', "cannot find the merge base of $branch with origin/$opt{'trunk'}")
		unless defined $base && length $base;

	my (undef, $ahead) = LandQueue::run_cmd('git', '-C', $root, 'rev-list', '--count',
		"origin/$opt{'trunk'}..$sha");
	finish(1, 'nothing', "$branch has no commits ahead of origin/$opt{'trunk'}")
		unless ($ahead // '') =~ /^\d+$/ && $ahead > 0;

	preflight($root, $sha);

	my ($hrc, $hooks) = LandQueue::run_cmd('git', '-C', $root, 'config', '--get', 'core.hooksPath');
	if ($hrc != 0 || !length $hooks) {
		finish(1, 'hooks', 'core.hooksPath is not set, so the commit guards never ran. '
			. "Set it once per clone: git config core.hooksPath .githooks");
	}

	# The backup is what makes a queue timeout a pause rather than a loss. It
	# needs no lock and collides with nobody, so it happens before the ticket.
	my ($prc, $pout) = LandQueue::run_cmd('git', '-C', $root, 'push', '--no-verify',
		'--force-with-lease', 'origin', "$sha:refs/heads/$branch");
	print STDERR "land_enqueue: the branch backup did not go through (the authority can still fetch it): $pout\n"
		if $prc != 0;

	if ($opt{'authority'}) {
		my $task = build_task_record($common, $root);
		my $arc = enqueue_on_authority($primary, $branch, $sha, $task);
		return ($branch, 1, $primary) if $arc == 0;
		exit $arc;
	}

	my $dir = LandQueue::queue_dir($common);
	# The ticket moves this worktree's claim to the slow landing lease and pulses
	# it, so a landing that waits behind a long wave does not go stale while the
	# agent keeps watch; a crashed agent still expires at the landing lease.
	LandQueue::claim_worktree_pulse($common, $root, phase => 'landing', tool => 'land_enqueue',
		next => 'landing queue (waiting for the verdict)');
	write_or_refresh($dir, {
		branch => $branch, sha => $sha, base => $base,
		worktree => $root, remote => 0,
		jobs => [ ticket_jobs($root, $base, $sha) ],
		task => build_task_record($common, $root),
	});
	return ($branch, 0, $primary);
}

# The jobs this branch completes: the `Jawn-Job:` trailer on its own commits
# (base..sha, so the trunk's history never leaks in) plus any explicit --job.
sub ticket_jobs {
	my ($root, $base, $sha) = @_;
	return LandQueue::parse_job_ids(LandQueue::commit_jobs($root, $base, $sha), @{ $opt{'job'} || [] });
}

# One wait, whichever queue owns the ticket. The authority path asks its own
# land_status over the same rail the enqueue used; a local ticket is read here.
# The status script owns the polling and the 0/1/2 verdict codes.
sub wait_for_verdict {
	my ($branch, $remote, $primary) = @_;
	my @args = ('--branch', $branch, '--wait', '--timeout', $opt{'timeout'});
	my ($rc, $out, $err);
	if ($remote) {
		($rc, $out, $err) = LandQueue::run_authority(
			host    => $opt{'authority'},
			port    => $opt{'authority_port'},
			root    => $opt{'authority_root'},
			script  => 'scripts/land_status.pl',
			args    => \@args,
			primary => $primary,
		);
	}
	else {
		($rc, $out, $err) = LandQueue::run_cmd_split($^X, "$FindBin::Bin/land_status.pl", @args);
	}
	$out =~ s/\s+$//;
	$err =~ s/\s+$//;
	print STDOUT "$out\n" if length $out;
	print STDERR "$err\n" if length $err;
	return $rc;
}

sub enqueue_on_authority {
	my ($primary, $branch, $sha, $task) = @_;
	my @fwd = (
		'--remote',
		'--branch', $branch,
		'--sha', $sha,
		'--box', hostname(),
		'--agent', agent_name(),
		'--reason', ($opt{'reason'} // ''),
		'--max-queue', $opt{'max_queue'},
	);
	push @fwd, '--json' if $opt{'json'};
	push @fwd, '--no-preflight' if $opt{'no_preflight'};
	push @fwd, '--allow-dirty' if $opt{'allow_dirty'};
	push @fwd, '--priority', $opt{'priority'} if defined $opt{'priority'};
	push @fwd, '--fixes-test', $_ for @{ $opt{'fixes_test'} || [] };
	push @fwd, '--job', $_ for @{ $opt{'job'} || [] };
	push @fwd, '--task-json', LandQueue::json()->encode($task)
		if ref $task eq 'HASH' && %{ $task };

	print STDERR "land_enqueue: pushed $branch; enqueueing on $opt{'authority'}\n"
		unless $opt{'json'} || LandQueue::is_local_host($opt{'authority'});

	my ($arc, $aout, $aerr) = LandQueue::run_authority(
		host    => $opt{'authority'},
		port    => $opt{'authority_port'},
		root    => $opt{'authority_root'},
		script  => 'scripts/land_enqueue.pl',
		args    => \@fwd,
		primary => $primary,
	);
	print STDOUT $aout if length $aout;
	print STDERR $aerr if length $aerr;
	if ($arc == 255) {
		print STDERR "land_enqueue: the authority $opt{'authority'} could not be reached; "
			. "the branch is safe on origin/$branch\n";
	}
	return $arc;
}

sub remote_enqueue {
	my ($root, $common, $primary) = repo_or_finish();

	my $branch = $opt{'branch'} // '';
	my $sha    = $opt{'sha'} // '';
	finish(1, 'usage', '--remote needs --branch and --sha') unless length $branch && length $sha;
	finish(1, 'trunk', "$branch is the trunk") if $branch eq $opt{'trunk'};

	my ($vrc) = LandQueue::run_cmd('git', '-C', $root, 'check-ref-format', '--branch', $branch);
	finish(1, 'branch', "'$branch' is not a valid branch name") if $vrc != 0;

	my ($frc, $fetch) = LandQueue::run_cmd('git', '-C', $root, 'fetch', 'origin', '--quiet');
	finish(1, 'fetch', "git fetch failed: $fetch") if $frc != 0;

	my ($brc, $origin_sha) = LandQueue::run_cmd('git', '-C', $root, 'rev-parse', '--verify',
		"refs/remotes/origin/$branch");
	finish(1, 'branch', "origin/$branch is not on origin; the worker must push it first: $origin_sha")
		if $brc != 0;
	finish(1, 'stale', "origin/$branch is $origin_sha, not the enqueued $sha; push it again")
		if $origin_sha ne $sha;

	my ($crc, $cout) = LandQueue::run_cmd('git', '-C', $root, 'cat-file', '-e', "$sha^{commit}");
	finish(1, 'stale', "the commit $sha is not in the repository: $cout") if $crc != 0;

	# The pre-commit hook guards the worker's own clone. A remote commit arrives
	# without that hook ever running here, so the authority checks the identity
	# the house publishes as before it accepts the ticket.
	if (!$ENV{'JAWNOS_ALLOW_FOREIGN_COMMIT'}) {
		my (undef, $name)  = LandQueue::run_cmd('git', '-C', $root, 'config', 'user.name');
		my (undef, $email) = LandQueue::run_cmd('git', '-C', $root, 'config', 'user.email');
		if (length $name && length $email) {
			my (undef, $idents) = LandQueue::run_cmd('git', '-C', $root, 'log', '-1',
				'--format=%an%x00%ae%x00%cn%x00%ce', $sha);
			my @id = split /\0/, ($idents // '');
			if (@id >= 4 && ($id[0] ne $name || $id[1] ne $email || $id[2] ne $name || $id[3] ne $email)) {
				finish(1, 'identity', "the commit is authored/committed as "
					. "$id[0] <$id[1]> / $id[2] <$id[3]>, but this house publishes as "
					. "$name <$email>. Re-commit it as the house, or set "
					. 'JAWNOS_ALLOW_FOREIGN_COMMIT=1 on the authority for an import');
			}
		}
	}

	my ($arc) = LandQueue::run_cmd('git', '-C', $root, 'merge-base', '--is-ancestor',
		$sha, "origin/$opt{'trunk'}");
	finish(1, 'nothing', "$branch is already merged into origin/$opt{'trunk'}") if $arc == 0;

	my (undef, $base) = LandQueue::run_cmd('git', '-C', $root, 'merge-base', "origin/$opt{'trunk'}", $sha);
	finish(1, 'branch', "cannot find the merge base of $branch with origin/$opt{'trunk'}")
		unless defined $base && length $base;

	my (undef, $ahead) = LandQueue::run_cmd('git', '-C', $root, 'rev-list', '--count',
		"origin/$opt{'trunk'}..$sha");
	finish(1, 'nothing', "$branch has no commits ahead of origin/$opt{'trunk'}")
		unless ($ahead // '') =~ /^\d+$/ && $ahead > 0;

	preflight($root, $sha);

	my ($hrc, $hooks) = LandQueue::run_cmd('git', '-C', $root, 'config', '--get', 'core.hooksPath');
	if ($hrc != 0 || !length $hooks) {
		finish(1, 'hooks', 'core.hooksPath is not set on the authority, so its commit guards never run. '
			. "Set it once per clone: git config core.hooksPath .githooks");
	}

	my $dir = LandQueue::queue_dir($common);
	write_or_refresh($dir, {
		branch => $branch, sha => $sha, base => $base,
		worktree => '', remote => 1,
		box => $opt{'box'} // 'remote',
		jobs => [ ticket_jobs($root, $base, $sha) ],
		task => build_task_record($common, ''),
	});
}

# The task-timing options are optional and come from the landing caller (the
# MCP server's scope survey totals, the Coding run's model speed) or from a
# forwarded --task-json. A bad value is refused before a ticket is written.
sub validate_task_opts {
	for my $k (qw(task_original task_survey_turns task_survey_topups
		task_tokens_in task_tokens_out task_tokens_cached task_model_ms)) {
		next unless defined $opt{$k} && length $opt{$k};
		(my $flag = $k) =~ tr/_/-/;
		finish(2, 'usage', "--$flag must be a non-negative integer")
			unless $opt{$k} =~ /^\d+$/;
	}
	if (defined $opt{'task_survey_minutes'} && length $opt{'task_survey_minutes'}) {
		finish(2, 'usage', '--task-survey-minutes must be a non-negative number')
			unless $opt{'task_survey_minutes'} =~ /^\d+(?:\.\d+)?$/;
	}
	if (defined $opt{'task_intent'} && length $opt{'task_intent'}) {
		finish(2, 'usage', '--task-intent must be build or research')
			unless $opt{'task_intent'} =~ /^(?:build|research)$/;
	}
	if (defined $opt{'task_scope'} && length $opt{'task_scope'}) {
		finish(2, 'usage', '--task-scope must be 4-120 characters of letters, digits, . _ : -')
			unless $opt{'task_scope'} =~ /^[A-Za-z0-9._:-]{4,120}$/;
	}
	if (defined $opt{'task_original'} && length $opt{'task_original'} && $opt{'task_original'} <= 0) {
		finish(2, 'usage', '--task-original must be a positive epoch time');
	}
	if (defined $opt{'task_json'} && length $opt{'task_json'}) {
		my $j = eval { JSON::PP->new->decode($opt{'task_json'}) };
		finish(2, 'usage', '--task-json must be a JSON object') unless ref $j eq 'HASH';
	}
}

# One task record for the ticket: the caller's timing flags, the worker's claim
# snapshot (id, start, paths, pulse count) and any forwarded --task-json. The
# coordinator adds the landing times and turns it into the final record; an
# empty hash is no record (a manual enqueue with no timing flags or claim).
sub build_task_record {
	my ($common, $root) = @_;
	my %task;
	if (defined $opt{'task_json'} && length $opt{'task_json'}) {
		my $j = eval { JSON::PP->new->decode($opt{'task_json'}) };
		%task = %$j if ref $j eq 'HASH';
	}
	if (defined $root && length $root && !$opt{'remote'}) {
		my $snap = LandQueue::task_claim_snapshot(LandQueue::worktree_claim($common, $root));
		for my $k (keys %$snap) {
			$task{$k} = $snap->{$k} unless exists $task{$k};
		}
	}
	$task{'scope'} = $opt{'task_scope'}
		if defined $opt{'task_scope'} && length $opt{'task_scope'};
	$task{'original_at'} = int($opt{'task_original'})
		if defined $opt{'task_original'} && $opt{'task_original'} =~ /^\d+$/ && $opt{'task_original'} > 0;
	$task{'survey_turns'} = int($opt{'task_survey_turns'})
		if defined $opt{'task_survey_turns'} && $opt{'task_survey_turns'} =~ /^\d+$/;
	$task{'survey_minutes'} = 0 + $opt{'task_survey_minutes'}
		if defined $opt{'task_survey_minutes'} && $opt{'task_survey_minutes'} =~ /^\d+(?:\.\d+)?$/;
	$task{'survey_topups'} = int($opt{'task_survey_topups'})
		if defined $opt{'task_survey_topups'} && $opt{'task_survey_topups'} =~ /^\d+$/;
	$task{'survey_intent'} = $opt{'task_intent'}
		if defined $opt{'task_intent'} && $opt{'task_intent'} =~ /^(?:build|research)$/;
	my $speed = LandQueue::task_speed_record(
		model => $opt{'task_model'}, provider => $opt{'task_provider'},
		tokens_in => $opt{'task_tokens_in'}, tokens_out => $opt{'task_tokens_out'},
		tokens_cached => $opt{'task_tokens_cached'}, model_ms => $opt{'task_model_ms'},
	);
	$task{'speed'} = $speed if ref $speed eq 'HASH' && %$speed;
	return %task ? \%task : undef;
}

# The same branch in the queue is a refreshed snapshot, not a second ticket. A
# running ticket is already in the coordinator's hands and must not move.
sub write_or_refresh {
	my ($dir, $w) = @_;
	my $branch = $w->{'branch'};
	my $existing = LandQueue::find_ticket($dir, branch => $branch, live => 1);
	if ($existing) {
		if (($existing->{'state'} // '') eq 'running') {
			finish(1, 'running', "$branch is already landing as ticket $existing->{'id'}");
		}
		$existing->{'sha'}        = $w->{'sha'};
		$existing->{'base'}       = $w->{'base'};
		$existing->{'reason'}     = $opt{'reason'} if defined $opt{'reason'};
		$existing->{'agent'}      = agent_name();
		$existing->{'box'}        = $w->{'box'} if defined $w->{'box'};
		$existing->{'remote'}     = $w->{'remote'};
		$existing->{'allow_dirty'} = $opt{'allow_dirty'} ? 1 : 0;
		$existing->{'priority'} = $opt{'priority'}
			if defined $opt{'priority'} && length $opt{'priority'};
		$existing->{'fixes_tests'} = [dedup_strings(@{ $opt{'fixes_test'} || [] })]
			if @{ $opt{'fixes_test'} || [] };
		$existing->{'worktree'}   = $w->{'worktree'} if defined $w->{'worktree'};
		$existing->{'jobs'}       = $w->{'jobs'} if defined $w->{'jobs'};
		$existing->{'task'}       = $w->{'task'} if ref $w->{'task'} eq 'HASH' && %{ $w->{'task'} };
		$existing->{'not_before'} = 0;
		LandQueue::write_ticket($dir, $existing);
		my $pos = LandQueue::position($dir, $existing->{'id'});
		my $kicked = kick_coordinator();
		output($existing, $pos, "refreshed $branch in ticket $existing->{'id'} (position $pos)", $kicked);
		return;
	}

	my $live = LandQueue::live_count($dir);
	finish(1, 'queue_full', "the landing queue already holds $live ticket(s); land one and enqueue again")
		if $live >= $opt{'max_queue'};

	my $id = LandQueue::next_id($dir);
	my $t = {
		id           => $id,
		branch       => $branch,
		sha          => $w->{'sha'},
		base         => $w->{'base'},
		worktree     => $w->{'worktree'},
		remote       => $w->{'remote'} ? 1 : 0,
		allow_dirty  => $opt{'allow_dirty'} ? 1 : 0,
		priority     => $opt{'priority'} // 'normal',
		fixes_tests  => [dedup_strings(@{ $opt{'fixes_test'} || [] })],
		jobs         => $w->{'jobs'} || [],
		( ref $w->{'task'} eq 'HASH' && %{ $w->{'task'} } ? ( task => $w->{'task'} ) : () ),
		box          => $w->{'box'} // hostname(),
		agent        => agent_name(),
		reason       => $opt{'reason'} // '',
		submitted_at => time,
		state        => 'queued',
		attempts     => 0,
		not_before   => 0,
		pid          => 0,
		started_at   => 0,
		finished_at  => 0,
		result       => {},
	};
	LandQueue::write_ticket($dir, $t);
	my $pos = LandQueue::position($dir, $id);
	LandQueue::event($dir, {
		event => 'enqueued', id => $id, branch => $branch, sha => $w->{'sha'},
		box => $t->{'box'}, agent => $t->{'agent'}, remote => $t->{'remote'},
		jobs => $t->{'jobs'},
	});
	my $kicked = kick_coordinator();
	output($t, $pos, "queued $branch as ticket $id (position $pos)", $kicked);
}

# The timer is the safety net; this makes the first ticket start now. systemd
# refuses a second start of an active oneshot harmlessly, and the running drain
# picks the new ticket up in its next pass. Only the non-interactive sudo path
# is tried: a direct `systemctl start` of a system unit opens a polkit prompt,
# and a password dialog on the user's screen is worse than the timer it saves.
# A box without passwordless sudo, or without systemd, keeps the timer. A test
# fixture sets LAND_TEST_DIR and must never reach the real unit.
sub kick_coordinator {
	return 0 if $opt{'no_kick'} || $ENV{'JAWNOS_LAND_NO_KICK'} || $ENV{'LAND_TEST_DIR'};
	my ($rc) = LandQueue::run_cmd('sudo', '-n', 'systemctl', '--no-block', 'start',
		'jawnos-land-coordinator.service');
	return $rc == 0 ? 1 : 0;
}

# Deduped, order-keeping list for ticket fields built from repeated flags.
sub dedup_strings {
	my %seen;
	return grep { length && !$seen{$_}++ } @_;
}

sub agent_name {
	return $opt{'agent'} if defined $opt{'agent'} && length $opt{'agent'};
	return $ENV{'JAWNOS_AGENT'} if defined $ENV{'JAWNOS_AGENT'} && length $ENV{'JAWNOS_AGENT'};
	return $ENV{'USER'} // 'unknown';
}

sub output {
	my ($t, $pos, $line, $kicked) = @_;
	# The ticket is not the landing: say where the verdict comes from, so nobody
	# deletes the worktree while the coordinator is still working on it.
	my $next = $opt{'wait'}
		? "waiting up to $opt{'timeout'}s for the verdict"
		: ($kicked
			? 'the coordinator was nudged and drains it now; '
				. "`perl scripts/land_status.pl --branch $t->{'branch'}` is the verdict; "
				. 'keep the worktree until it lands'
			: 'the coordinator drains it within a minute; '
				. "`perl scripts/land_status.pl --branch $t->{'branch'}` is the verdict; "
				. 'keep the worktree until it lands');
	$next = ($kicked
			? 'the authority was nudged and drains it now; '
			: 'the authority drains it; ')
		. "`perl scripts/land_status.pl --authority <host> --branch $t->{'branch'}` is the verdict; "
		. 'keep the worktree until it lands'
		if $t->{'remote'} && !$opt{'wait'};
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({
			ok => 1, id => $t->{'id'}, branch => $t->{'branch'}, sha => $t->{'sha'},
			position => $pos, remote => $t->{'remote'} ? 1 : 0,
			jobs => $t->{'jobs'} || [],
			( ref $t->{'task'} eq 'HASH' && %{ $t->{'task'} } ? ( task => $t->{'task'} ) : () ),
		}), "\n";
		print STDERR "land_enqueue: $line\nland_enqueue: $next\n";
	}
	else {
		print "land_enqueue: $line\nland_enqueue: $next\n";
	}
}

sub finish {
	my ($code, $class, $message) = @_;
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({
			ok => 0, code => $code, reason_class => $class, message => $message // '',
		}), "\n";
	}
	print STDERR "land_enqueue: refused: $message\n" if $code != 0;
	exit $code;
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
land_enqueue.pl - put one committed branch in the landing queue
  perl scripts/land_enqueue.pl [--branch B] [--reason TEXT] [--agent NAME]
                               [--job JOB_ID] [--trunk main] [--max-queue 12] [--json]
                               [--wait] [--timeout 300] [--no-kick]
                               [--no-preflight] [--allow-dirty]
                               [--authority HOST] [--authority-root PATH]
                               [--authority-port 8022]
  --job JOB_ID marks a claim-board job (scripts/agent_jobs.pl) to complete when
  the ticket lands; repeated, and combined with any `Jawn-Job: 00000042` commit
  trailer on the branch (base..sha). Leave both off for a partial branch: it
  completes no job.
  --wait holds this call until the ticket lands (exit 0), is refused (exit 1)
  or --timeout seconds pass (exit 2). --json cannot be combined with --wait.
  Before writing the ticket it refuses when the branch needs a rebase: its
  merge conflicts with the trunk on a real file, or it carries merge commits
  (LandQueue::prescan_ticket, the coordinator's own test, so the refusal reads
  the same as a refused ticket). The agent rebases its worktree itself
  (git fetch origin && git rebase origin/<trunk>, or perl scripts/coding_rebase.pl
  for the Coding agent), resolves the named files, re-runs the scoped tests,
  commits, and enqueues again; a generated file or shared doc the lander
  regenerates or union-merges does not count. A branch that merges cleanly
  stays queued and is told how far behind the trunk it was. --no-preflight
  skips the checks.
  --allow-dirty sets JAWNOS_ALLOW_DIRTY_PRIMARY=1 here and records it on the
  ticket: the coordinator lands it but does not fast-forward the primary over
  its uncommitted work (promotion meets that later).
  --priority normal|urgent|blocker and --fixes-test TEST (repeated) are the
  triage declaration (land_status --triage): a ticket fixing an escalated
  trunk blocker lands alone, ahead of FIFO, and naming a --fixes-test sets
  --priority blocker. urgent jumps ordinary tickets. Re-enqueueing keeps the
  stored declaration unless the flags are passed again.
  Task timing (optional, from the landing caller): --task-scope, --task-original,
  --task-survey-turns, --task-survey-minutes, --task-survey-topups, --task-intent,
  --task-model, --task-provider, --task-tokens-in, --task-tokens-out,
  --task-tokens-cached and --task-model-ms. The worktree's claim snapshot is
  added automatically; the ticket's `task` record and the landed event keep the
  task's wall time and model output tokens per second as background.
  Writing the ticket nudges the coordinator unit to start a wave now
  (sudo -n systemctl); --no-kick (or JAWNOS_LAND_NO_KICK=1) leaves that to
  the timer.
  Run it from the worktree whose branch you want landed. --authority hands the
  ticket to another checkout (default root $HOME/jawnos there, ssh port 8022).
  --remote is the authority's own half and is normally not run by hand.
USAGE
	exit $code;
}
