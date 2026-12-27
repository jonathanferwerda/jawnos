#!/usr/bin/perl

# The process ledger: every PID an agent, a test runner or an MCP server starts,
# recorded beside the test slot pool so a later sweep can tell a live job from a
# left-over one.
#
#   perl scripts/process_ledger.pl list                 # JSON lines, one per record
#   perl scripts/process_ledger.pl record --pid N [--kind runner] [--owner P]
#   perl scripts/process_ledger.pl remove --pid N
#
# Why: when a runner or a launcher dies without cleaning up, its children are
# reparented to init (ppid 1) and nothing signals them again - a fake-cargo
# shell spinning at 70 % CPU, a fake_model server, a headless test binary. The
# pid alone is not enough to kill later because pids are reused, so each record
# also carries the process start time (/proc/<pid>/stat field 22) and its
# command line; orphan_reaper.pl signals a recorded process only while both
# still match.
#
# The ledger lives in the same per-user directory as the test slot pool
# (JAWNOS_TEST_SLOTS_DIR, else HOME/.president/jawnos-test-slots-$<), so every
# suite on the box and the reaper meet in one place. One JSON file per pid:
# <dir>/process-ledger/<pid>.json. A write is atomic (temp file + rename), so a
# sweep never parses half a record.

package ProcessLedger;

use strict;
use warnings;

use Cwd ();
use File::Basename ();
use File::Path ();
use File::Spec ();
use JSON::PP ();

sub dir {
	return $ENV{'JAWNOS_PROCESS_LEDGER_DIR'}
		if defined $ENV{'JAWNOS_PROCESS_LEDGER_DIR'} && length $ENV{'JAWNOS_PROCESS_LEDGER_DIR'};
	# test_budget.pl owns the slot-pool path; ask it so both follow one override.
	my $here = File::Basename::dirname(__FILE__);
	$here = Cwd::abs_path($here) if defined $here && !File::Spec->file_name_is_absolute($here);
	if (defined $here && -f "$here/test_budget.pl") {
		require "$here/test_budget.pl";
		my $slots = TestBudget::slots_dir() if defined &TestBudget::slots_dir;
		return "$slots/process-ledger" if defined $slots && length $slots;
	}
	my $base = defined $ENV{'HOME'} && length $ENV{'HOME'}
		? "$ENV{'HOME'}/.president"
		: File::Spec->tmpdir;
	return "$base/jawnos-test-slots-$</process-ledger";
}

sub _proc_root {
	return $ENV{'JAWNOS_PROC_ROOT'} || '/proc';
}

# Start time (clock ticks since boot) and command line of a pid, read from
# /proc. Returns undef when the process is gone or unreadable.
sub proc_identity {
	my ($pid, $root) = @_;
	$root = _proc_root() unless defined $root;
	return undef unless defined $pid && $pid =~ /^\d+$/;
	open(my $sfh, '<', "$root/$pid/stat") or return undef;
	local $/;
	my $raw = <$sfh> // '';
	close $sfh;
	my $close = rindex($raw, ')');
	return undef if $close < 0;
	my @f = split ' ', substr($raw, $close + 1);
	return undef unless @f >= 20;
	open(my $cfh, '<', "$root/$pid/cmdline") or return undef;
	my $cl = <$cfh> // '';
	close $cfh;
	my @args = grep { length } split /\0/, $cl;
	return { start_ticks => $f[19] + 0, cmdline => \@args };
}

sub record {
	my (%a) = @_;
	my $pid = $a{'pid'};
	return 0 unless defined $pid && $pid =~ /^\d+$/ && $pid > 1;
	my $base = $a{'dir'} || dir();
	eval { File::Path::make_path($base) unless -d $base };
	return 0 unless -d $base && -w $base;
	my $ident = proc_identity($pid, $a{'proc_root'});
	my $rec = {
		pid         => $pid + 0,
		owner       => defined $a{'owner'} ? $a{'owner'} + 0 : $$,
		kind        => $a{'kind'} // 'child',
		started     => time(),
		start_ticks => $ident ? $ident->{'start_ticks'} : undef,
		cmdline     => $ident ? $ident->{'cmdline'} : ($a{'cmdline'} || []),
	};
	my $json = JSON::PP->new->canonical->encode($rec);
	my $file = "$base/$pid.json";
	my $tmp  = "$base/.$pid.$$.tmp";
	open(my $fh, '>', $tmp) or return 0;
	print {$fh} $json, "\n";
	close $fh or do { unlink $tmp; return 0 };
	rename($tmp, $file) or do { unlink $tmp; return 0 };
	return 1;
}

sub remove {
	my ($pid, $base) = @_;
	return 0 unless defined $pid && $pid =~ /^\d+$/;
	$base = dir() unless defined $base;
	return unlink("$base/$pid.json") ? 1 : 0;
}

sub entries {
	my ($base) = @_;
	$base = dir() unless defined $base;
	my @out;
	opendir(my $dh, $base) or return \@out;
	for my $name (sort readdir $dh) {
		next unless $name =~ /^(\d+)\.json$/;
		open(my $fh, '<', "$base/$name") or next;
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $rec = eval { JSON::PP->new->decode($raw) };
		next unless ref $rec eq 'HASH' && defined $rec->{'pid'};
		push @out, $rec;
	}
	closedir $dh;
	return \@out;
}

unless (caller) {
	require Getopt::Long;
	my %opt = (pid => undef, kind => undef, owner => undef);
	Getopt::Long::GetOptions(
		'pid=s'   => \$opt{'pid'},
		'kind=s'  => \$opt{'kind'},
		'owner=s' => \$opt{'owner'},
		'help|?'  => sub {
			print "usage: process_ledger.pl list | record --pid N [--kind K] [--owner P] | remove --pid N\n";
			exit 0;
		},
	) or exit 2;
	my $cmd = shift(@ARGV) // 'list';
	if ($cmd eq 'list') {
		my $json = JSON::PP->new->canonical;
		print $json->encode($_), "\n" for @{ entries() };
		exit 0;
	}
	elsif ($cmd eq 'record') {
		exit(record(pid => $opt{'pid'}, kind => $opt{'kind'}, owner => $opt{'owner'}) ? 0 : 1);
	}
	elsif ($cmd eq 'remove') {
		exit(remove($opt{'pid'}) ? 0 : 1);
	}
	print STDERR "process_ledger: unknown command $cmd (want list, record, remove)\n";
	exit 2;
}

1;
