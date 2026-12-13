#!/usr/bin/perl

# The Coding agent's own process.
#
# It is not a prefork worker under President: the tree is torn down and rebuilt
# on every restart, and a coding run is minutes long. The master (./jawn) starts
# this process, keeps its pid in ~/.president/coding.pid, replaces it if it
# dies, and - deliberately - leaves it running when it restarts the tree. A run
# in flight therefore survives the restart its own "restart" step asks for, and
# the panel reattaches to it (see lib/JawnOS/Domain/Coding.pm).
#
# Its whole job is to consume the `coding` queue from the same Minion database
# the tree enqueues into. Manager is booted so the job can use the checked
# toolset and the conversation store; no listener is opened.
use strict;
use warnings;
use FindBin;
use POSIX ();
use lib "$FindBin::Bin/../lib";
use Mojo::JSON qw(decode_json);
use File::Slurp qw(read_file);
use JawnOS::Platform::Paths ();

$ENV{PURPOSE} = 'coding';
$ENV{MOJO_HOME} ||= "$FindBin::Bin/..";
chdir "$FindBin::Bin/.." or die "could not chdir to the tree: $!";
# keep the process list honest for ./jawn's pid-file check and for an operator
$0 = 'perl ./perl/Coding.pl';
# This process's output is a log (./jawn appends it to ~/coding.log), so flush
# each line: the recycle below prints and leaves with POSIX::_exit, which skips
# a buffered write.
$| = 1;

require JawnOS;
my $app = JawnOS->new;

my $minion = &subs::coding_minion();
my $worker = $minion->worker;

# How many coding runs this worker takes at once. `coding_workers` in config.json
# is clamped 1..4 and defaults to 2; the environment wins so a test can pin it.
# Each run gets its own worktree, so the writers stay apart.
sub coding_worker_count {
	my $n = $ENV{'JAWNOS_CODING_WORKERS'};
	if (!defined $n || $n !~ /^[0-9]+$/) {
		my $config = eval {
			my $path = JawnOS::Platform::Paths::config_path();
			my $text = -f $path ? read_file($path) : '';
			length $text ? decode_json($text) : {};
		};
		$n = (ref $config eq 'HASH') ? $config->{'coding_workers'} : undef;
	}
	$n = 2 unless defined $n && "$n" =~ /^[0-9]+$/;
	$n += 0;
	$n = 1 if $n < 1;
	$n = 4 if $n > 4;
	return $n;
}

# Up to `coding_workers` runs at a time (config.json, clamped 1..4, default 2).
# Each run has its own worktree, so two writers no longer share the checkout.
$worker->status->{jobs} = coding_worker_count();
# No spare slot: the count is the hard capacity, not a soft one with a slot kept
# in reserve beside it.
$worker->status->{spare} = 0;
# Only the queue a coding run is enqueued on. The tree's own Minion worker
# keeps the default queue, so neither can pick up the other's work.
$worker->status->{queues} = ['coding'];

# This process outlives the tree on purpose, so it is also the one thing that
# would keep running yesterday's code after a push. It compares ./VERSION with
# what it booted under and leaves, so the master starts the current build. The
# check runs on 'wait', which Minion emits before every dequeue - not only when
# every slot is free - so it must refuse to leave under an active run: the pool is
# `coding_workers` wide (default 2), and an exit here would take the live job with
# it and fail it at the next boot. Both outcomes write one line to the log.
my $boot_version = &subs::jawn_version();
my $hold_version;
$worker->on(wait => sub {
	&subs::jawn_version_forget();
	my $now = &subs::jawn_version();
	return unless defined $now && length $now && $now ne $boot_version;
	# The worker's own job list is the only exact "am I running something" fact;
	# status->{jobs} is the capacity, not the count in use. A finished job is
	# pruned before this event, so an empty list really is idle.
	my $active = @{ $worker->{jobs} || [] };
	if ($active) {
		# One line per landed version, not one per poll: a run can be minutes.
		# A silent hold is also what a renamed Minion field would look like, so
		# this line is the operator's evidence that the guard is alive.
		if (!defined $hold_version || $hold_version ne $now) {
			$hold_version = $now;
			print STDOUT "coding worker: holding the recycle under $active active run(s) (booted $boot_version, tree $now)\n";
		}
		return;
	}
	print STDOUT "coding worker: recycling (booted $boot_version, tree $now)\n";
	POSIX::_exit(0);
});

# This process is the only coding worker the house starts. A job still marked
# 'active' at boot therefore belongs to a worker that is gone (the machine
# rebooted, or the process was killed); nobody will ever finish it, and the panel
# would poll a run that can never move until Minion's own repair notices. Fail it
# now, and put the reason in its snapshot so a re-opened thread says what happened.
sub coding_fail_orphaned_runs {
	my ($minion) = @_;
	my $jobs = eval { $minion->jobs({ states => ['active'] }) };
	return 0 unless $jobs;
	my $failed = 0;
	$jobs->each(sub {
		my ($info) = @_;
		my $id = ref $info eq 'HASH' ? $info->{'id'} : undef;
		return unless defined $id && $id =~ /^[0-9]+$/;
		my $why = 'the background coding process restarted while this run was in flight';
		my $state = eval { &subs::coding_run_state_load($id) } || {};
		if (ref $state eq 'HASH' && scalar keys %{$state}) {
			$state->{'state'} = 'failed';
			$state->{'error'} = $why;
			$state->{'updated'} = &subs::rightNow();
			delete $state->{'current'};
			delete $state->{'pending_commit'};
			eval { &subs::coding_run_state_save($id, $state) };
			eval { &subs::coding_run_push($id, $state->{'conversation'}) };
			# A Pen handoff this worker never got to finish still owes the room
			# an answer: file the reason there, like a failed run's finish does.
			eval { &subs::coding_pen_reply($id, $state) };
		}
		eval { $minion->job($id)->fail($why) };
		$failed++;
	});
	return $failed;
}
&coding_fail_orphaned_runs($minion);

$worker->run;
