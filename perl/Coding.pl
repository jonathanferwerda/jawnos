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
# No spare slot: the count is the capacity, and Minion would otherwise keep room
# for another job beside it and never reach 'wait' while a run is going.
$worker->status->{spare} = 0;
# Only the queue a coding run is enqueued on. The tree's own Minion worker
# keeps the default queue, so neither can pick up the other's work.
$worker->status->{queues} = ['coding'];

# This process outlives the tree on purpose, so it is also the one thing that
# would keep running yesterday's code after a push. Between jobs - never while
# one is active - it compares ./VERSION with what it booted under and leaves, so
# the master starts the current build. (Minion emits 'wait' only when none of its
# slots holds a job; 'busy' is an active-job state.)
my $boot_version = &subs::jawn_version();
$worker->on(wait => sub {
	&subs::jawn_version_forget();
	my $now = &subs::jawn_version();
	return unless defined $now && length $now && $now ne $boot_version;
	POSIX::_exit(0);
});

$worker->run;
