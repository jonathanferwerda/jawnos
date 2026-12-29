#!/usr/bin/perl

# The test budget: one formula for every suite on the box.
#
# A dev box is not always the same size. The suite has to use the cores it
# finds without filling all of them -- the manager, the database and the editor
# need a slice too -- and the landing gate needs a guaranteed share so it is not
# starved by agents iterating at the same time. This module owns that arithmetic
# so the runner, the lander and the tests cannot drift apart.
#
#   perl scripts/test_budget.pl              one line: the budget on this box
#   perl scripts/test_budget.pl --json       machine-readable
#   perl scripts/test_budget.pl --cores 16   what a 16-core box would use
#   perl scripts/test_budget.pl --slots 8 --reserve 2 --land-jobs 4
#
# The formula, for C cores:
#
#   headroom    = clamp(int(C / 4), 1, 4)   cores the house keeps
#   capacity    = max(1, C - headroom)      test slots the whole box may run
#   reserve     = clamp(int(capacity / 3), 1, capacity - 1)
#                                           slots only the landing gate may lock
#   lander jobs = clamp(int(capacity * 2 / 3), 2, capacity)
#   iterate jobs= capacity - reserve        what the agents share when no gate runs
#
# On 8 cores that is capacity 6, reserve 2, lander 4: the gate gets four, the
# agents share six when it is idle and two while it runs, and two cores stay for
# the house. On 16 cores it is capacity 12, reserve 4, lander 8; on 4 cores,
# capacity 3, reserve 1, lander 2. A bigger box is not capped at eight.
#
# Overrides, for a test, a migration preview or a constrained cgroup:
#   JAWNOS_TEST_CORES      pretend the box has this many cores
#   JAWNOS_TEST_HEADROOM   cores to keep for the house
#   JAWNOS_TEST_SLOTS      the pool's capacity
#   JAWNOS_TEST_RESERVE    slots only the lander may lock
#   JAWNOS_LAND_JOBS       the lander's suite job count
#
# The gate lease. A landing wave writes a small file in the slot directory
# (gate_write) before its suite starts. An iterate runner outside a suite reads
# it (gate_active) and starts no new child beyond capacity - jobs while the lease
# is live, so the gate begins on a box it controls instead of three agents
# saturating it. Children already running finish; only new starts yield. A lease
# older than JAWNOS_GATE_LEASE_MAX (default 3600 s), or whose pid is gone, is
# ignored, so a killed coordinator cannot wedge iterate work forever. The slot
# directory prefers HOME/.president -- the stable path every suite shares,
# including the systemd lander -- over XDG_RUNTIME_DIR, so the lander's lease and
# the agents' pool always meet in one place; XDG_RUNTIME_DIR and /tmp are
# fallbacks.

package TestBudget;

use strict;
use warnings;

use Errno ();
use File::Path ();
use File::Spec ();

sub cores {
	my $env = $ENV{'JAWNOS_TEST_CORES'};
	return $1 + 0 if defined $env && $env =~ /^\s*(\d+)\s*$/ && $1 > 0;

	# nproc respects a cgroup's CPU quota, which is what a systemd-limited QA
	# lane should see; the other probes are the portable fallbacks.
	for my $probe (
		['nproc'],
		['getconf', '_NPROCESSORS_ONLN'],
		['sysctl', '-n', 'hw.ncpu'],
	) {
		open(my $fh, '-|', @$probe) or next;
		my $out = <$fh>;
		close $fh;
		next unless defined $out && $out =~ /^\s*(\d+)\s*$/;
		return $1 + 0 if $1 > 0;
	}
	return 4;
}

sub headroom {
	my ($cores) = @_;
	$cores = cores() unless defined $cores;
	my $env = $ENV{'JAWNOS_TEST_HEADROOM'};
	return $1 + 0 if defined $env && $env =~ /^\s*(\d+)\s*$/;
	my $h = int($cores / 4);
	$h = 1 if $h < 1;
	$h = 4 if $h > 4;
	return $h;
}

sub capacity {
	my ($cores) = @_;
	$cores = cores() unless defined $cores;
	my $env = $ENV{'JAWNOS_TEST_SLOTS'};
	return $1 + 0 if defined $env && $env =~ /^\s*(\d+)\s*$/ && $1 > 0;
	my $c = $cores - headroom($cores);
	return $c > 0 ? $c : 1;
}

sub reserve {
	my ($capacity) = @_;
	$capacity = capacity() unless defined $capacity;
	my $max = $capacity - 1;
	$max = 0 if $max < 0;

	my $env = $ENV{'JAWNOS_TEST_RESERVE'};
	if (defined $env && $env =~ /^\s*(\d+)\s*$/) {
		my $r = $1 + 0;
		$r = $max if $r > $max;
		return $r;
	}

	my $r = int($capacity / 3);
	$r = 1 if $r < 1;
	$r = $max if $r > $max;
	return $r;
}

sub lander_jobs {
	my ($capacity) = @_;
	$capacity = capacity() unless defined $capacity;
	my $env = $ENV{'JAWNOS_LAND_JOBS'};
	if (defined $env && $env =~ /^\s*(\d+)\s*$/ && $1 > 0) {
		my $j = $1 + 0;
		$j = $capacity if $j > $capacity;
		return $j;
	}

	my $j = int($capacity * 2 / 3);
	$j = 2 if $j < 2;
	$j = $capacity if $j > $capacity;
	$j = 1 if $j < 1;
	return $j;
}

sub iterate_jobs {
	my ($capacity) = @_;
	$capacity = capacity() unless defined $capacity;
	my $j = $capacity - reserve($capacity);
	return $j > 0 ? $j : 1;
}

sub plan {
	my ($cores) = @_;
	$cores = cores() unless defined $cores;
	my $capacity = capacity($cores);
	return {
		cores        => $cores,
		headroom     => headroom($cores),
		capacity     => $capacity,
		reserve      => reserve($capacity),
		lander_jobs  => lander_jobs($capacity),
		iterate_jobs => iterate_jobs($capacity),
	};
}

# --- the gate lease ----------------------------------------------------------

# The lease lives beside the slot pool, in the same per-user directory the runner
# uses, so a test that overrides JAWNOS_TEST_SLOTS_DIR moves both together.
# HOME wins over XDG_RUNTIME_DIR on purpose: the systemd lander has HOME but no
# XDG_RUNTIME_DIR while an agent shell has both, and HOME/.president is the one
# path every suite resolves.
sub slots_dir {
	return $ENV{'JAWNOS_TEST_SLOTS_DIR'}
		if defined $ENV{'JAWNOS_TEST_SLOTS_DIR'} && length $ENV{'JAWNOS_TEST_SLOTS_DIR'};
	return "$ENV{'HOME'}/.president/jawnos-test-slots-$<"
		if defined $ENV{'HOME'} && length $ENV{'HOME'};
	my $base = defined $ENV{'XDG_RUNTIME_DIR'} && length $ENV{'XDG_RUNTIME_DIR'}
		? $ENV{'XDG_RUNTIME_DIR'}
		: File::Spec->tmpdir;
	return "$base/jawnos-test-slots-$<";
}

sub gate_path {
	return slots_dir() . '/gate.lease';
}

# Write the lease atomically: a temp file in the same directory, then rename over
# the old one, so an iterate runner never reads a half-written record. Returns
# false if the directory cannot be made or written (read-only /tmp, no
# permission); the caller carries on without the lease rather than failing the
# landing.
sub gate_write {
	my ($jobs) = @_;
	return 0 unless defined $jobs && $jobs =~ /^\s*\d+\s*$/;
	my $dir = slots_dir();
	eval { File::Path::make_path($dir) unless -d $dir };
	return 0 unless -d $dir && -w $dir;
	# A live lease belongs to the lander that wrote it. Do not take it over:
	# whoever overwrites a live lease could clear it when its own run ends and
	# leave an still-running landing wave with no lease, so the iterate suites
	# start refilling the slots the wave is waiting for. Our own lease (same
	# pid) or a stale one may be replaced.
	my $live = gate_active();
	return 1 if $live && $live->{'pid'} != $$;
	my $tmp = "$dir/gate.lease.$$";
	open(my $fh, '>', $tmp) or return 0;
	print {$fh} "$$ " . time() . " " . ($jobs + 0) . "\n";
	close $fh or do { unlink $tmp; return 0 };
	rename($tmp, gate_path()) or do { unlink $tmp; return 0 };
	return 1;
}

# The lease record: "<pid> <epoch-seconds> <jobs>", or undef when missing or
# malformed.
sub gate_read {
	open(my $fh, '<', gate_path()) or return undef;
	my $line = <$fh>;
	close $fh;
	return undef unless defined $line && $line =~ /^\s*(\d+)\s+(\d+)\s+(\d+)\s*$/;
	return { pid => $1 + 0, at => $2 + 0, jobs => $3 + 0 };
}

# The lease only counts while it is young and its writer is still alive. The
# owner may be a different uid in a shared /tmp, where kill(0, $pid) returns 0
# and sets EPERM: that still means live.
sub gate_active {
	my $lease = gate_read();
	return undef unless $lease;
	my $max = 3600;
	if (defined $ENV{'JAWNOS_GATE_LEASE_MAX'} && $ENV{'JAWNOS_GATE_LEASE_MAX'} =~ /^\s*(\d+)\s*$/) {
		$max = $1 + 0;
	}
	return undef if time() - $lease->{'at'} > $max;
	return undef unless $lease->{'pid'} > 0;
	return undef if kill(0, $lease->{'pid'}) == 0 && $! != Errno::EPERM();
	return $lease;
}

sub gate_clear {
	my ($owner) = @_;
	$owner = $$ unless defined $owner;
	my $lease = gate_read();
	# Only the owner clears a live lease. A second land process (a promotion
	# beside a landing) or a stray clear must not delete the running wave's
	# lease; a stale or absent lease is always safe to remove.
	return if $lease && $lease->{'pid'} != $owner && gate_active();
	unlink gate_path();
	return;
}

# Is $pid one of this process's ancestors (parent, grandparent, ...)? The
# lander that wrote the lease starts the suite runner as its child, so the
# runner may raise that lease without taking over a lease another lander owns.
# Linux /proc gives the ppid; elsewhere only the direct parent can be checked.
sub _proc_ppid {
	my ($pid) = @_;
	open(my $fh, '<', "/proc/$pid/stat") or return 0;
	my $line = <$fh>;
	close $fh;
	return 0 unless defined $line;
	# comm is in parentheses and may hold spaces or parentheses itself, so
	# the state and ppid are the fields after the last ')'.
	my ($rest) = $line =~ /\)\s+(.*)\z/;
	return 0 unless defined $rest;
	my @f = split ' ', $rest;
	return ($f[1] // 0) + 0;
}

sub _ancestor_pid {
	my ($pid) = @_;
	return 0 unless defined $pid && $pid =~ /^\d+$/ && $pid > 0;
	my $cur = $$;
	for (1 .. 32) {
		my $ppid = _proc_ppid($cur);
		if (!$ppid && $cur == $$) {
			$ppid = eval { require POSIX; POSIX::getppid() } || 0;
		}
		last unless $ppid && $ppid > 0 && $ppid != $cur;
		return 1 if $ppid == $pid;
		$cur = $ppid;
		last if $cur == 1;
	}
	return 0;
}

# Raise the gate lease to the whole capacity. A land runner calls this before
# its `# suite: exclusive` phase: an exclusive test needs every slot in the
# pool, while iterate runners under the normal lease (capacity - jobs) keep
# starting new children and hold the slots the exclusive test is waiting for
# until the suite times out. With jobs = capacity iterate allowed is 0, so no
# new iterate child starts and the running ones drain. When a live lease is an
# ancestor's (the coordinator, agent_land or promoter that spawned this suite)
# the lease keeps that pid, so its own gate_clear still owns and removes it;
# a live lease another process holds is left alone. The returned flag says
# whether this process wrote the lease and must gate_clear it afterwards.
sub gate_claim_all {
	my ($slots) = @_;
	$slots = capacity() unless defined $slots && $slots =~ /^\d+$/ && $slots > 0;
	my $live = gate_active();
	my $owner = $$;
	if ($live) {
		$owner = $live->{'pid'};
		return 0 if $owner != $$ && !_ancestor_pid($owner);
	}
	my $dir = slots_dir();
	eval { File::Path::make_path($dir) unless -d $dir };
	return 0 unless -d $dir && -w $dir;
	my $tmp = "$dir/gate.lease.$$";
	open(my $fh, '>', $tmp) or return 0;
	print {$fh} "$owner " . time() . " " . ($slots + 0) . "\n";
	close $fh or do { unlink $tmp; return 0 };
	rename($tmp, gate_path()) or do { unlink $tmp; return 0 };
	return $owner == $$ ? 1 : 0;
}

unless (caller) {
	my $json = 0;
	while (@ARGV) {
		my $arg = shift @ARGV;
		if    ($arg eq '--json')          { $json = 1 }
		elsif ($arg eq '--cores')         { $ENV{'JAWNOS_TEST_CORES'} = shift @ARGV }
		elsif ($arg =~ /^--cores=(.*)$/)  { $ENV{'JAWNOS_TEST_CORES'} = $1 }
		elsif ($arg eq '--slots')         { $ENV{'JAWNOS_TEST_SLOTS'} = shift @ARGV }
		elsif ($arg eq '--reserve')       { $ENV{'JAWNOS_TEST_RESERVE'} = shift @ARGV }
		elsif ($arg eq '--land-jobs')     { $ENV{'JAWNOS_LAND_JOBS'} = shift @ARGV }
		elsif ($arg eq '--help' || $arg eq '-h') {
			print "Usage: perl scripts/test_budget.pl [--json] [--cores N] "
				. "[--slots N] [--reserve N] [--land-jobs N]\n";
			exit 0;
		}
		else {
			print STDERR "test_budget: unknown argument $arg\n";
			exit 2;
		}
	}

	my $p = plan();
	if ($json) {
		require JSON::PP;
		print JSON::PP->new->canonical->encode($p), "\n";
	}
	else {
		my @v = @{$p}{qw(cores headroom capacity reserve lander_jobs iterate_jobs)};
		printf "cores %d, headroom %d, capacity %d, reserve %d, lander jobs %d, iterate jobs %d\n", @v;
	}
	exit 0;
}

1;
