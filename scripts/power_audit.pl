#!/usr/bin/perl
# power_audit.pl - where the running tree's CPU, memory, wakeups and I/O go.
#
#   perl scripts/power_audit.pl [--interval SEC] [--top N] [--log-hours N]
#                               [--pid PID] [--log FILE] [--json] [--no-log]
#                               [--help]
#
# Samples the live JawnOS tree through /proc: every descendant of the master
# (President, the prefork pools and workers, the resident loops and their
# children), grouping them by the job name in ~/.president/jobs/<pid>.job and
# by the server pool they belong to. CPU is the delta of utime+stime; wakeups
# are voluntary context switches (the sleeping/waking count that matters for a
# battery); I/O is rchar/wchar; memory is RSS and PSS where smaps_rollup allows
# it. The manager log is folded in for the same window: per-utility CPU from
# the utility tick cost lines, and resident heartbeat expiries / tree
# recoveries, which is how a loop that kills its own tree shows up.
#
# Read-only: it opens /proc, the job files and the log, and writes nothing.

use strict;
use warnings;

use FindBin ();
use JSON::PP ();
use POSIX ();
use Time::HiRes qw(time sleep);

my $ROOT = "$FindBin::Bin/..";

# ---- pure helpers -----------------------------------------------------------

sub power_audit_round {
	my ($value, $digits) = @_;
	return undef unless defined $value;
	$digits = 2 unless defined $digits;
	return 0 + sprintf("%.${digits}f", $value);
}

sub power_audit_usage {
	return <<'USAGE';
power_audit.pl - sample the JawnOS tree's power use and summarize its log

  perl scripts/power_audit.pl [--interval SEC] [--top N] [--log-hours N]
                              [--pid PID] [--root-name NAME] [--log FILE]
                              [--json] [--no-log]

  --interval SEC   seconds between the two /proc samples (default 5)
  --top N          rows in the human group/process tables (default 15)
  --log-hours N    manager.log window to summarize (default 24; 0 skips it)
  --pid PID        tree root to sample (default ~/.president/pid)
  --root-name NAME label for the sampled tree's root process (default
                   'President master'; webui_audit.pl names a client tree)
  --log FILE       manager log to read (default config.json logfile)
  --json           print one stable JSON object instead of the tables
  --no-log         skip the manager-log summary
  --help           this text

Read-only. CPU is the delta of a process's utime+stime; wakeups are voluntary
context switches per second; memory is RSS and PSS (PSS is the true share when
forked workers share pages). The log summary ranks utility jobs by CPU and
reports resident heartbeat expiries and tree recoveries, so a loop that dies
under its lease and restarts the tree is visible at a glance.
USAGE
}

sub power_audit_descendants {
	my ($root, $ppid_map) = @_;
	return [] unless defined $root && $root =~ /^\d+$/;
	$ppid_map = {} unless ref $ppid_map eq 'HASH';
	my %children;
	foreach my $pid ( keys %{$ppid_map} ) {
		my $parent = $ppid_map->{$pid};
		next unless defined $parent && $parent =~ /^\d+$/;
		push @{ $children{$parent} }, $pid;
	}
	my %seen = ( $root => 1 );
	my @order = ( $root );
	my @queue = ( $root );
	while ( @queue ) {
		my $pid = shift @queue;
		foreach my $child ( sort { $a <=> $b } @{ $children{$pid} || [] } ) {
			next if $seen{$child}++;
			push @order, $child;
			push @queue, $child;
		}
	}
	return \@order;
}

# Fold one interval of normalized process samples into groups and totals.
# A sample record carries: pid, ppid, ticks, voluntary, rchar, wchar, rss_kb,
# pss_kb, name, group. Snapshots are pid => record.
sub power_audit_report {
	my ($before, $after, $opts) = @_;
	$before = {} unless ref $before eq 'HASH';
	$after  = {} unless ref $after  eq 'HASH';
	$opts   = {} unless ref $opts   eq 'HASH';
	my $interval = $opts->{'interval'} || 1;
	$interval = 0.001 if $interval <= 0;
	my $clk = $opts->{'clk'} || 100;
	$clk = 1 if $clk <= 0;
	my $cores = $opts->{'cores'} || 1;
	$cores = 1 if $cores <= 0;

	my @processes;
	my %group;
	my %tot = (
		processes => 0, cpu_pct => 0, rss_mb => 0, pss_mb => 0,
		wakeups_per_s => 0, read_kb_per_s => 0, write_kb_per_s => 0,
	);
	my $pss_seen = 0;
	my $rss_seen = 0;
	foreach my $pid ( sort { $a <=> $b } keys %{$after} ) {
		my $now = $after->{$pid};
		next unless ref $now eq 'HASH';
		my $was = ref $before->{$pid} eq 'HASH' ? $before->{$pid} : undef;
		my $dticks = $was ? (($now->{'ticks'} // 0) - ($was->{'ticks'} // 0)) : 0;
		$dticks = 0 if $dticks < 0;
		my $dwake = $was ? (($now->{'voluntary'} // 0) - ($was->{'voluntary'} // 0)) : 0;
		$dwake = 0 if $dwake < 0;
		my $dread = $was ? (($now->{'rchar'} // 0) - ($was->{'rchar'} // 0)) : 0;
		$dread = 0 if $dread < 0;
		my $dwrite = $was ? (($now->{'wchar'} // 0) - ($was->{'wchar'} // 0)) : 0;
		$dwrite = 0 if $dwrite < 0;
		my $cpu = $dticks / $clk / $interval * 100;
		my $wake = $dwake / $interval;
		my $read = $dread / 1024 / $interval;
		my $write = $dwrite / 1024 / $interval;
		my $rss_mb = defined $now->{'rss_kb'} ? $now->{'rss_kb'} / 1024 : undef;
		my $pss_mb = defined $now->{'pss_kb'} ? $now->{'pss_kb'} / 1024 : undef;
		my $group = $now->{'group'} || $now->{'name'} || 'other';
		my $name = $now->{'name'} || $group;
		my $row = {
			pid => 0 + $pid,
			ppid => defined $now->{'ppid'} ? 0 + $now->{'ppid'} : undef,
			group => $group,
			name => $name,
			cpu_pct => power_audit_round($cpu, 2),
			rss_mb => defined $rss_mb ? power_audit_round($rss_mb, 1) : undef,
			pss_mb => defined $pss_mb ? power_audit_round($pss_mb, 1) : undef,
			wakeups_per_s => power_audit_round($wake, 1),
			read_kb_per_s => power_audit_round($read, 1),
			write_kb_per_s => power_audit_round($write, 1),
			($was ? () : (new => 1)),
		};
		push @processes, $row;
		$pss_seen++ if defined $pss_mb;
		$rss_seen++ if defined $rss_mb;
		$tot{'processes'}++;
		$tot{'cpu_pct'} += $cpu;
		$tot{'rss_mb'} += $rss_mb if defined $rss_mb;
		$tot{'pss_mb'} += $pss_mb if defined $pss_mb;
		$tot{'wakeups_per_s'} += $wake;
		$tot{'read_kb_per_s'} += $read;
		$tot{'write_kb_per_s'} += $write;
		my $g = $group{$group} ||= {
			name => $group, processes => 0,
			cpu_pct => 0, rss_mb => 0, pss_mb => 0, pss_count => 0,
			wakeups_per_s => 0, read_kb_per_s => 0, write_kb_per_s => 0,
		};
		$g->{'processes'}++;
		$g->{'cpu_pct'} += $cpu;
		$g->{'rss_mb'} += $rss_mb if defined $rss_mb;
		if (defined $pss_mb) { $g->{'pss_mb'} += $pss_mb; $g->{'pss_count'}++; }
		$g->{'wakeups_per_s'} += $wake;
		$g->{'read_kb_per_s'} += $read;
		$g->{'write_kb_per_s'} += $write;
	}

	@processes = sort {
		($b->{'cpu_pct'} // 0) <=> ($a->{'cpu_pct'} // 0)
			|| ($b->{'pss_mb'} // $b->{'rss_mb'} // 0) <=> ($a->{'pss_mb'} // $a->{'rss_mb'} // 0)
			|| $a->{'pid'} <=> $b->{'pid'}
	} @processes;
	my @groups = map {
		my $g = $group{$_};
		{
			name => $g->{'name'},
			processes => $g->{'processes'},
			cpu_pct => power_audit_round($g->{'cpu_pct'}, 2),
			rss_mb => power_audit_round($g->{'rss_mb'}, 1),
			($g->{'pss_count'} ? (pss_mb => power_audit_round($g->{'pss_mb'}, 1)) : ()),
			wakeups_per_s => power_audit_round($g->{'wakeups_per_s'}, 1),
			read_kb_per_s => power_audit_round($g->{'read_kb_per_s'}, 1),
			write_kb_per_s => power_audit_round($g->{'write_kb_per_s'}, 1),
		}
	} sort {
		($group{$b}->{'cpu_pct'} // 0) <=> ($group{$a}->{'cpu_pct'} // 0)
			|| ($group{$b}->{'pss_mb'} // $group{$b}->{'rss_mb'} // 0)
				<=> ($group{$a}->{'pss_mb'} // $group{$a}->{'rss_mb'} // 0)
			|| ($group{$a}->{'name'} // '') cmp ($group{$b}->{'name'} // '')
	} keys %group;

	return {
		window_seconds => 0 + $interval,
		cores => 0 + $cores,
		totals => {
			processes => $tot{'processes'},
			cpu_pct => power_audit_round($tot{'cpu_pct'}, 2),
			cpu_pct_of_machine => power_audit_round($tot{'cpu_pct'} / $cores, 2),
			rss_mb => power_audit_round($tot{'rss_mb'}, 1),
			($pss_seen ? (pss_mb => power_audit_round($tot{'pss_mb'}, 1)) : ()),
			pss_available => $pss_seen ? 1 : 0,
			wakeups_per_s => power_audit_round($tot{'wakeups_per_s'}, 1),
			read_kb_per_s => power_audit_round($tot{'read_kb_per_s'}, 1),
			write_kb_per_s => power_audit_round($tot{'write_kb_per_s'}, 1),
		},
		groups => \@groups,
		processes => \@processes,
	};
}

# Fold manager.log lines (already reduced to the interesting ones or not) into
# utility-job cost totals and resident-restart counts. `cutoff` is a local
# 'YYYY-MM-DD HH:MM:SS' string; lines older than it are skipped when given.
sub power_audit_log_summary {
	my ($lines, $opts) = @_;
	$lines = [] unless ref $lines eq 'ARRAY';
	$opts = {} unless ref $opts eq 'HASH';
	my $cutoff = $opts->{'cutoff'};
	my %jobs;
	my %resident;
	my %expired;
	my ($recoveries, $fourth) = (0, 0);
	foreach my $line ( @{$lines} ) {
		next unless defined $line && length $line;
		if (defined $cutoff && length $cutoff) {
			my ($ts) = $line =~ /^\[([^\]]+)\]/;
			next unless defined $ts && substr($ts, 0, 19) ge $cutoff;
		}
		if ($line =~ /utility tick \d+: .*?\bran \d+ \(([^)]*)\)/) {
			foreach my $part ( split /;\s*/, $1 ) {
				next unless $part =~ /^(\S+)\s+(\d+)\/(\d+)ms\s*$/;
				my ($name, $wall, $cpu) = ($1, $2 + 0, $3 + 0);
				my $j = $jobs{$name} ||= {
					name => $name, runs => 0,
					total_wall_ms => 0, total_cpu_ms => 0,
				};
				$j->{'runs'}++;
				$j->{'total_wall_ms'} += $wall;
				$j->{'total_cpu_ms'} += $cpu;
			}
		}
		if ($line =~ /\bsubprocess (.+?) pid \d+ heartbeat expired\b/) {
			$expired{$1}++;
		}
		if ($line =~ /\bresident (.+?) pid \d+ left (?:without reporting|a fourth time)\b/) {
			$resident{$1}++;
		}
		$recoveries++ if $line =~ /\brecovering the tree\b/;
		$fourth++ if $line =~ /\bleft a fourth time this hour\b/;
	}
	my @jobs = map {
		my $j = $jobs{$_};
		my $runs = $j->{'runs'} || 0;
		%$j = (
			%$j,
			total_cpu_s => power_audit_round($j->{'total_cpu_ms'} / 1000, 2),
			avg_cpu_ms => $runs ? power_audit_round($j->{'total_cpu_ms'} / $runs, 1) : 0,
			avg_wall_ms => $runs ? power_audit_round($j->{'total_wall_ms'} / $runs, 1) : 0,
		);
		$j;
	} sort {
		($jobs{$b}->{'total_cpu_ms'} // 0) <=> ($jobs{$a}->{'total_cpu_ms'} // 0)
			|| ($jobs{$a}->{'name'} // '') cmp ($jobs{$b}->{'name'} // '')
	} keys %jobs;
	my @resident = map { { name => $_, count => $resident{$_} } }
		sort { $resident{$b} <=> $resident{$a} || $a cmp $b } keys %resident;
	my @expired = map { { name => $_, count => $expired{$_} } }
		sort { $expired{$b} <=> $expired{$a} || $a cmp $b } keys %expired;
	return {
		hours => (defined $opts->{'hours'} ? 0 + $opts->{'hours'} : undef),
		cutoff => $cutoff,
		jobs => \@jobs,
		resident_deaths => \@resident,
		heartbeat_expiries => \@expired,
		tree_recoveries => $recoveries,
		fourth_time_restarts => $fourth,
	};
}

sub power_audit_human {
	my ($report, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $top = $opts->{'top'} || 15;
	$top = 1 if $top < 1;
	my $t = $report->{'totals'} || {};
	my $cores = $report->{'cores'} || 1;
	my $out = '';
	$out .= sprintf("power audit - tree pid %s, %.1f s sample\n",
		(defined $report->{'tree_pid'} ? $report->{'tree_pid'} : '?'),
		($report->{'window_seconds'} || 0));
	$out .= sprintf("  cpu        %.2f%% of one core (%.2f%% of %d cores)\n",
		($t->{'cpu_pct'} // 0), ($t->{'cpu_pct_of_machine'} // 0), $cores);
	$out .= sprintf("  processes  %d\n", ($t->{'processes'} // 0));
	if ($t->{'pss_available'} && defined $t->{'pss_mb'}) {
		$out .= sprintf("  memory     %.0f MB PSS (%.0f MB RSS sum; shared pages counted per process)\n",
			$t->{'pss_mb'}, ($t->{'rss_mb'} // 0));
	}
	else {
		$out .= sprintf("  memory     %.0f MB RSS sum (shared pages counted per process)\n",
			($t->{'rss_mb'} // 0));
	}
	$out .= sprintf("  wakeups    %.1f/s (voluntary context switches)\n", ($t->{'wakeups_per_s'} // 0));
	$out .= sprintf("  i/o        read %.0f KB/s, write %.0f KB/s\n",
		($t->{'read_kb_per_s'} // 0), ($t->{'write_kb_per_s'} // 0));

	my @groups = @{ $report->{'groups'} || [] };
	if (@groups) {
		$out .= sprintf("\nby group (top %d of %d)\n", ($top < @groups ? $top : scalar @groups), scalar @groups);
		$out .= sprintf("  %8s %5s %9s %9s %8s %10s  %s\n",
			'CPU%', 'procs', 'PSS MB', 'RSS MB', 'wake/s', 'read KB/s', 'group');
		for my $g ( @groups[ 0 .. ($top < @groups ? $top : scalar @groups) - 1 ] ) {
			$out .= sprintf("  %8.2f %5d %9s %9.1f %8.1f %10.1f  %s\n",
				($g->{'cpu_pct'} // 0), ($g->{'processes'} // 0),
				(defined $g->{'pss_mb'} ? sprintf('%.1f', $g->{'pss_mb'}) : '-'),
				($g->{'rss_mb'} // 0), ($g->{'wakeups_per_s'} // 0),
				($g->{'read_kb_per_s'} // 0), ($g->{'name'} // '?'));
		}
	}
	my @procs = @{ $report->{'processes'} || [] };
	if (@procs) {
		$out .= sprintf("\ntop processes (top %d of %d)\n", ($top < @procs ? $top : scalar @procs), scalar @procs);
		$out .= sprintf("  %8s %8s %9s %8s %7s  %s\n", 'CPU%', 'pid', 'PSS MB', 'RSS MB', 'wake/s', 'process');
		for my $p ( @procs[ 0 .. ($top < @procs ? $top : scalar @procs) - 1 ] ) {
			$out .= sprintf("  %8.2f %8d %9s %8.1f %7.1f  %s\n",
				($p->{'cpu_pct'} // 0), $p->{'pid'},
				(defined $p->{'pss_mb'} ? sprintf('%.1f', $p->{'pss_mb'}) : '-'),
				($p->{'rss_mb'} // 0), ($p->{'wakeups_per_s'} // 0),
				$p->{'name'} // '?');
		}
	}
	my $log = $report->{'log'};
	if (ref $log eq 'HASH') {
		my $hours = defined $log->{'hours'} ? $log->{'hours'} : 0;
		$out .= sprintf("\nmanager log - last %s h\n", $hours);
		if ($log->{'error'}) {
			$out .= '  ' . $log->{'error'} . "\n";
		}
		my @jobs = @{ $log->{'jobs'} || [] };
		if (@jobs) {
			$out .= "  utility jobs by total CPU\n";
			$out .= sprintf("  %9s %6s %9s %9s  %s\n", 'CPU s', 'runs', 'avg ms', 'avg wall', 'job');
			my $n = @jobs > 12 ? 12 : scalar @jobs;
			for my $j ( @jobs[ 0 .. $n - 1 ] ) {
				$out .= sprintf("  %9.2f %6d %9.1f %9.1f  %s\n",
					($j->{'total_cpu_s'} // 0), ($j->{'runs'} // 0),
					($j->{'avg_cpu_ms'} // 0), ($j->{'avg_wall_ms'} // 0),
					($j->{'name'} // '?'));
			}
		}
		my $recoveries = $log->{'tree_recoveries'} || 0;
		my $fourth = $log->{'fourth_time_restarts'} || 0;
		my @deaths = @{ $log->{'resident_deaths'} || [] };
		my @expired = @{ $log->{'heartbeat_expiries'} || [] };
		if ($recoveries || $fourth || @deaths || @expired) {
			$out .= sprintf("  tree recoveries: %d%s\n", $recoveries,
				($fourth ? " ($fourth fourth-time waits)" : ''));
			if (@deaths) {
				$out .= '  resident deaths: '
					. join(', ', map { $_->{'name'} . ' x' . $_->{'count'} } @deaths) . "\n";
			}
			if (@expired) {
				$out .= '  heartbeat expiries: '
					. join(', ', map { $_->{'name'} . ' x' . $_->{'count'} } @expired) . "\n";
			}
		}
		else {
			$out .= "  no resident restarts in window\n";
		}
	}
	return $out;
}

# ---- live readers -----------------------------------------------------------

sub power_audit_home {
	return length($ENV{'HOME'} || '') ? $ENV{'HOME'} : '';
}

sub power_audit_expand_home {
	my ($path) = @_;
	return '' unless defined $path;
	my $home = power_audit_home();
	$path =~ s{^~}{$home} if length $home;
	return $path;
}

sub power_audit_default_log {
	my $cfg_path = "$ROOT/config.json";
	if (open(my $fh, '<', $cfg_path)) {
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $cfg = eval { JSON::PP->new->decode($raw // '') };
		my $log = ref $cfg eq 'HASH' ? ($cfg->{'logfile'} // '') : '';
		return power_audit_expand_home($log) if length $log;
	}
	return power_audit_expand_home('~/manager.log');
}

sub power_audit_ncpu {
	my $n = 0;
	if (open(my $fh, '<', '/proc/cpuinfo')) {
		while ( my $line = <$fh> ) { $n++ if $line =~ /^processor\s*:/; }
		close $fh;
	}
	return $n > 0 ? $n : 1;
}

sub power_audit_clk {
	my $clk = eval { POSIX::sysconf(POSIX::_SC_CLK_TCK()) };
	return (defined $clk && $clk > 0) ? $clk : 100;
}

sub power_audit_job_names {
	my ($home) = @_;
	my %names;
	return \%names unless length $home;
	for my $file ( glob("$home/.president/jobs/*.job") ) {
		open(my $fh, '<', $file) or next;
		my $line = <$fh> // '';
		close $fh;
		if ($line =~ /^\s*(\d+)\s+\S+\s+\S+\s+(.+?)\s*$/) {
			$names{$1} = $2;
		}
	}
	return \%names;
}

sub power_audit_read_cmd {
	my ($pid) = @_;
	open(my $fh, '<', "/proc/$pid/cmdline") or return '';
	local $/;
	my $cmd = <$fh> // '';
	close $fh;
	$cmd =~ s/\0/ /g;
	$cmd =~ s/\s+/ /g;
	$cmd =~ s/^\s+|\s+$//g;
	return $cmd;
}

# The fallback name for a process that has no job file: the executable's basename
# from its cmdline. Chromium rewrites its cmdline as one space-separated string
# rather than NUL-separated arguments, so the first whitespace-delimited token
# is taken; taking the segment after the last slash named the renderer after a
# path inside its own flags ('resources --disable-...').
sub power_audit_name_from_cmdline {
	my ($raw) = @_;
	return '' unless defined $raw && length $raw;
	my ($first) = $raw =~ /^\s*([^\0\s]+)/;
	return '' unless defined $first && length $first;
	my ($base) = $first =~ m{([^/]+)$};
	$base = $first unless defined $base && length $base;
	return $base // '';
}

sub power_audit_read_name {
	my ($pid) = @_;
	if (open(my $fh, '<:raw', "/proc/$pid/cmdline")) {
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $name = power_audit_name_from_cmdline($raw);
		return $name if length $name;
	}
	if (open(my $fh, '<', "/proc/$pid/comm")) {
		my $comm = <$fh> // '';
		close $fh;
		$comm =~ s/\s+//g;
		return $comm if length $comm;
	}
	return '';
}

sub power_audit_read_proc {
	my ($pid) = @_;
	open(my $stat, '<', "/proc/$pid/stat") or return undef;
	my $line = <$stat>;
	close $stat;
	return undef unless defined $line;
	$line =~ s/^.*\)\s+// or return undef;
	my @f = split /\s+/, $line;
	return undef unless @f >= 20;
	my %rec = (
		pid => 0 + $pid,
		ppid => 0 + ($f[1] // 0),
		ticks => ($f[11] // 0) + ($f[12] // 0),
	);
	if (open(my $status, '<', "/proc/$pid/status")) {
		while ( my $s = <$status> ) {
			if ($s =~ /^VmRSS:\s+(\d+)\s+kB/) { $rec{'rss_kb'} = $1 + 0; }
			elsif ($s =~ /^voluntary_ctxt_switches:\s+(\d+)/) { $rec{'voluntary'} = $1 + 0; }
			elsif ($s =~ /^Threads:\s+(\d+)/) { $rec{'threads'} = $1 + 0; }
		}
		close $status;
	}
	if (open(my $smaps, '<', "/proc/$pid/smaps_rollup")) {
		while ( my $s = <$smaps> ) {
			if ($s =~ /^Pss:\s+(\d+)\s+kB/) { $rec{'pss_kb'} = $1 + 0; last; }
		}
		close $smaps;
	}
	if (open(my $io, '<', "/proc/$pid/io")) {
		while ( my $s = <$io> ) {
			if ($s =~ /^rchar:\s+(\d+)/) { $rec{'rchar'} = $1 + 0; }
			elsif ($s =~ /^wchar:\s+(\d+)/) { $rec{'wchar'} = $1 + 0; }
		}
		close $io;
	}
	return \%rec;
}

sub power_audit_tree_snapshot {
	my ($root, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $home = defined $opts->{'home'} ? $opts->{'home'} : power_audit_home();
	my (%ppid, %cmd);
	for my $dir ( glob('/proc/[0-9]*') ) {
		my ($pid) = $dir =~ m{/(\d+)$};
		next unless defined $pid;
		open(my $stat, '<', "$dir/stat") or next;
		my $line = <$stat>;
		close $stat;
		next unless defined $line && $line =~ s/^.*\)\s+//;
		my @f = split /\s+/, $line;
		$ppid{$pid} = 0 + ($f[1] // 0);
		$cmd{$pid} = power_audit_read_cmd($pid) if $pid == $root;
	}
	my $pids = power_audit_descendants($root, \%ppid);
	my $names = power_audit_job_names($home);
	my %snap;
	for my $pid ( @{$pids} ) {
		my $rec = power_audit_read_proc($pid);
		next unless $rec;
		$rec->{'ppid'} = $ppid{$pid} if exists $ppid{$pid};
		my ($name, $group);
		if ($pid == $root) {
			my $root_name = (defined $opts->{'root_name'} && length $opts->{'root_name'}) ? $opts->{'root_name'} : 'President master';
			($name, $group) = ($root_name, $root_name);
		}
		elsif (defined $names->{$pid} && length $names->{$pid}) {
			($name, $group) = ($names->{$pid}, $names->{$pid});
		}
		else {
			my $cmdline = $cmd{$pid} // power_audit_read_cmd($pid);
			if ($cmdline =~ /\bjawn\s+autoscale\s+(\S+)/) {
				$name = $group = 'autoscale ' . $1;
			}
			else {
				my ($ancestor, $p, %seen) = (undef, $ppid{$pid});
				while ( defined $p && $p > 1 && !$seen{$p}++ ) {
					if ( defined $names->{$p} && length $names->{$p} ) {
						$ancestor = $names->{$p};
						last;
					}
					last if $p == $root;
					$p = $ppid{$p};
				}
				if (defined $ancestor) {
					$group = $ancestor;
					$name = "$ancestor worker";
				}
				else {
					$group = 'other';
					$name = power_audit_read_name($pid);
					$name = 'subprocess' unless length $name;
				}
			}
		}
		$rec->{'name'} = $name;
		$rec->{'group'} = $group;
		$snap{$pid} = $rec;
	}
	return \%snap;
}

sub power_audit_read_log_lines {
	my ($path, $cutoff) = @_;
	my @lines;
	open(my $fh, '<', $path) or return (undef, "cannot read $path: $!");
	while ( my $line = <$fh> ) {
		chomp $line;
		next unless $line =~ /\butility tick\s+\d+:|\bheartbeat expired\b|\bleft without reporting\b|\bleft a fourth time\b|\brecovering the tree\b/;
		if (defined $cutoff && length $cutoff) {
			my ($ts) = $line =~ /^\[([^\]]+)\]/;
			next unless defined $ts && substr($ts, 0, 19) ge $cutoff;
		}
		push @lines, $line;
	}
	close $fh;
	return (\@lines, undef);
}

# ---- CLI --------------------------------------------------------------------

sub main {
	my @argv = @_;
	my %opt = (
		interval => 5,
		top => 15,
		log_hours => 24,
		log => undef,
		pid => undef,
		root_name => 'President master',
		json => 0,
		no_log => 0,
		help => 0,
	);
	for ( my $i = 0; $i < @argv; $i++ ) {
		my $a = $argv[$i];
		if ($a eq '--help' || $a eq '-h') { $opt{'help'} = 1; }
		elsif ($a eq '--json') { $opt{'json'} = 1; }
		elsif ($a eq '--no-log') { $opt{'no_log'} = 1; }
		elsif ($a =~ /^--interval=(.+)$/) { $opt{'interval'} = $1; }
		elsif ($a eq '--interval' && defined $argv[$i + 1]) { $opt{'interval'} = $argv[++$i]; }
		elsif ($a =~ /^--top=(\d+)$/) { $opt{'top'} = $1; }
		elsif ($a eq '--top' && defined $argv[$i + 1]) { $opt{'top'} = $argv[++$i]; }
		elsif ($a =~ /^--log-hours=(\d+)$/) { $opt{'log_hours'} = $1; }
		elsif ($a eq '--log-hours' && defined $argv[$i + 1]) { $opt{'log_hours'} = $argv[++$i]; }
		elsif ($a =~ /^--pid=(\d+)$/) { $opt{'pid'} = $1; }
		elsif ($a eq '--pid' && defined $argv[$i + 1]) { $opt{'pid'} = $argv[++$i]; }
		elsif ($a =~ /^--log=(.+)$/) { $opt{'log'} = $1; }
		elsif ($a eq '--log' && defined $argv[$i + 1]) { $opt{'log'} = $argv[++$i]; }
		elsif ($a =~ /^--root-name=(.+)$/) { $opt{'root_name'} = $1; }
		elsif ($a eq '--root-name' && defined $argv[$i + 1]) { $opt{'root_name'} = $argv[++$i]; }
		elsif ($a eq '--') { last; }
		else { print STDERR "power_audit: unknown option $a (try --help)\n"; return 2; }
	}
	if ($opt{'help'}) { print power_audit_usage(); return 0; }

	my $interval = 0 + ($opt{'interval'} // 5);
	if ($interval <= 0 || $interval > 300) {
		print STDERR "power_audit: --interval must be between 0 and 300 seconds\n";
		return 2;
	}
	my $top = int($opt{'top'} // 15);
	$top = 1 if $top < 1;
	my $log_hours = int($opt{'log_hours'} // 24);
	$log_hours = 0 if $log_hours < 0;

	my $pid = $opt{'pid'};
	if (!defined $pid || !length $pid) {
		my $pid_file = power_audit_expand_home('~/.president/pid');
		if (open(my $fh, '<', $pid_file)) {
			my $raw = <$fh> // '';
			close $fh;
			($pid) = $raw =~ /(\d+)/;
		}
	}
	if (!defined $pid || $pid !~ /^\d+$/ || !-d "/proc/$pid") {
		print STDERR "power_audit: no live President tree (give --pid PID, or check ~/.president/pid)\n";
		return 2;
	}

	my $before = power_audit_tree_snapshot($pid, { root_name => $opt{'root_name'} });
	if (!exists $before->{$pid}) {
		print STDERR "power_audit: cannot read process $pid from /proc\n";
		return 2;
	}
	sleep $interval;
	my $after = power_audit_tree_snapshot($pid, { root_name => $opt{'root_name'} });
	my $cores = power_audit_ncpu();
	my $clk = power_audit_clk();
	my $report = power_audit_report($before, $after, {
		interval => $interval, cores => $cores, clk => $clk,
	});
	$report->{'tree_pid'} = 0 + $pid;

	if (!$opt{'no_log'} && $log_hours > 0) {
		my $log_path = defined $opt{'log'} && length $opt{'log'}
			? power_audit_expand_home($opt{'log'})
			: power_audit_default_log();
		my $cutoff = POSIX::strftime('%Y-%m-%d %H:%M:%S', localtime(time() - $log_hours * 3600));
		my ($lines, $err) = power_audit_read_log_lines($log_path, $cutoff);
		my $summary = power_audit_log_summary($lines || [], {
			cutoff => $cutoff, hours => $log_hours,
		});
		$summary->{'path'} = $log_path;
		$summary->{'error'} = $err if defined $err;
		$report->{'log'} = $summary;
	}

	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode($report), "\n";
		return 0;
	}
	print power_audit_human($report, { top => $top });
	return 0;
}

exit(main(@ARGV)) unless caller;

1;
