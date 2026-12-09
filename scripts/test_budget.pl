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

package TestBudget;

use strict;
use warnings;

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
