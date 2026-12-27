#!/usr/bin/perl

# orphan_reaper.pl - stop build/test helpers whose launcher died.
#
#   perl scripts/orphan_reaper.pl --dry-run    # say what would be reaped
#   perl scripts/orphan_reaper.pl              # reap
#   perl scripts/orphan_reaper.pl --json       # machine-readable report
#   perl scripts/orphan_reaper.pl --proc-root /tmp/fake-proc --dry-run
#
# Two sources of candidates, both conservative:
#
#   1. The process ledger (scripts/process_ledger.pl). Runners and launchers
#      record each child's pid, start time and command line. A record whose
#      owner pid is gone while the child still runs is a leak: the launcher
#      died without cleaning up. The child's start time and command line must
#      still match the record before any signal, because pids are reused.
#   2. A shape scan of /proc for the leaks seen on this box: an orphaned
#      (ppid 1) process with a deleted cwd or an executable/script under a temp
#      directory that no longer exists, plus the fake helpers a test leaves
#      behind (fake-cargo, fake_model.pl --serve, an agent_write_mcp.pl or
#      `http.server` standing in a deleted temp checkout). A process younger
#      than --min-age (default 600 s) is never touched, and a launcher that is
#      still alive is left alone: only ppid 1 counts by default.
#
# What it never does: signal the house (jawn, Manager.pl, President.pl,
# Websocket.pl, Coding.pl, Alarm.pl, Music.pl, land_coordinator/land_worker,
# ssh, systemd, the desktop or its QtWebEngine tree), a process on the ledger
# whose owner is alive, or anything it cannot prove is still the process it
# scanned.
#
# Exit: 0 unless the proc root is unreadable - the report is the product.

use strict;
use warnings;

use Errno ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use POSIX ();
use Cwd ();
use FindBin ();
use File::Basename ();
{
	my $here = File::Basename::dirname(__FILE__);
	$here = Cwd::abs_path($here);
	require "$here/process_ledger.pl" if defined $here && -f "$here/process_ledger.pl";
}

# Command lines that are never reaped, whatever their state: the house itself
# and the machinery that is supposed to survive a dead parent.
my @PROTECTED = (
	qr{(?:^|/)jawn$},
	qr{(?:^|/)jawn\b},
	qr{\bPresident\.pl\b},
	qr{\bManager\.pl\b},
	qr{\bWebsocket\.pl\b},
	qr{\bCoding\.pl\b},
	qr{\bAlarm\.pl\b},
	qr{\bMusic\.pl\b},
	qr{\bland_coordinator\.pl\b},
	qr{\bland_worker\b},
	qr{\bland_status\.pl\b},
	qr{\bremote_machine\.pl\b},
	qr{/usr/sbin/sshd\b},
	qr{/usr/lib/systemd/},
	qr{/usr/sbin/cron\b},
	qr{\bQtWebEngineProcess\b},
	qr{\bjawnos-desktop\b},
	qr{\bxvfb-run\b},
	qr{/usr/bin/Xvfb\b},
);

sub protected_cmd {
	my ($cmdline) = @_;
	my $line = ref $cmdline ? join(' ', @{$cmdline}) : ($cmdline // '');
	for my $re (@PROTECTED) {
		return 1 if $line =~ $re;
	}
	return 0;
}

# Is this command line one of the known leak shapes? Pure, so a test can drive
# it without a real /proc. $cwd is the readlink of /proc/<pid>/cwd ("... (deleted)"
# when the directory is gone).
sub leak_shape {
	my ($cmdline, $cwd) = @_;
	my $line = ref $cmdline ? join(' ', @{$cmdline}) : ($cmdline // '');
	$cwd = '' unless defined $cwd;
	return 'fake-cargo' if $line =~ m{/fake-cargo(?:\s|$)} || $line =~ m{^/bin/sh\s+/tmp/[^/]+/fake-cargo};
	return 'fake-model' if $line =~ m{/fake_model\.pl\b};
	return 'deleted-checkout' if $line =~ m{/agent_write_mcp\.pl\b} && $cwd =~ /\(deleted\)\s*$/;
	return 'temp-http-server' if $line =~ m{-m http\.server\b} && ($cwd =~ /\(deleted\)\s*$/ || $cwd =~ m{^/tmp/});
	return 'deleted-cwd' if $cwd =~ /\(deleted\)\s*$/;
	return 'deleted-script' if $line =~ m{(?:^|\s)(/tmp/[^\s'"]+)} && !-e $1;
	return undef;
}

# The reap decision for one scanned record, or undef to leave it alone. A record
# is { pid, ppid, pgid, age_s, cmdline, cwd }. Pure.
sub reap_reason {
	my ($rec, $opt) = @_;
	return undef if protected_cmd($rec->{'cmdline'});
	return undef if ($rec->{'age_s'} // 0) < $opt->{'min_age'};
	my $why = leak_shape($rec->{'cmdline'}, $rec->{'cwd'});
	return undef unless defined $why;
	# Only an orphan by default: a live launcher owns its child and must be
	# allowed to finish with it.
	my $ppid = $rec->{'ppid'} // 0;
	return undef unless $ppid == 1 || ($opt->{'max_age'} // 0) > 0 && $rec->{'age_s'} >= $opt->{'max_age'};
	return $why;
}

sub read_stat {
	my ($root, $pid) = @_;
	open(my $fh, '<', "$root/$pid/stat") or return undef;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $close = rindex($raw, ')');
	return undef if $close < 0;
	my @f = split ' ', substr($raw, $close + 1);
	return undef unless @f >= 20;
	return {
		state      => $f[0],
		ppid       => $f[1] + 0,
		pgid       => $f[2] + 0,
		start_ticks => $f[19] + 0,
	};
}

sub read_cmdline {
	my ($root, $pid) = @_;
	open(my $fh, '<', "$root/$pid/cmdline") or return undef;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my @args = grep { length } split /\0/, $raw;
	return @args ? \@args : undef;
}

sub read_cwd {
	my ($root, $pid) = @_;
	my $link = readlink("$root/$pid/cwd");
	return defined $link ? $link : '';
}

sub scan {
	my ($root) = @_;
	my $hz = POSIX::sysconf(POSIX::_SC_CLK_TCK()) || 100;
	my $uptime = 0;
	if (open(my $fh, '<', "$root/uptime")) {
		my $line = <$fh> // '';
		close $fh;
		($uptime) = $line =~ /^([\d.]+)/;
	}
	my @out;
	opendir(my $dh, $root) or return \@out;
	for my $name (readdir $dh) {
		next unless $name =~ /^\d+$/;
		my $stat = read_stat($root, $name);
		next unless $stat && $stat->{'start_ticks'};
		next if ($stat->{'state'} // '') eq 'Z';
		my $cmdline = read_cmdline($root, $name);
		next unless $cmdline;
		push @out, {
			pid         => $name + 0,
			ppid        => $stat->{'ppid'},
			pgid        => $stat->{'pgid'},
			start_ticks => $stat->{'start_ticks'},
			age_s       => $uptime - $stat->{'start_ticks'} / $hz,
			cmdline     => $cmdline,
			cwd         => read_cwd($root, $name),
		};
	}
	closedir $dh;
	return \@out;
}

sub alive {
	my ($pid) = @_;
	return 0 unless defined $pid && $pid =~ /^\d+$/ && $pid > 1;
	return 1 if kill(0, $pid) || $! == Errno::EPERM();
	return 0;
}

# The record must still describe the process at that pid before it is signalled.
sub still_same {
	my ($rec, $root) = @_;
	my $stat = read_stat($root, $rec->{'pid'});
	return 0 unless $stat && $stat->{'start_ticks'} && defined $rec->{'start_ticks'};
	return 0 unless $stat->{'start_ticks'} == $rec->{'start_ticks'};
	my $cmd = read_cmdline($root, $rec->{'pid'});
	return 0 unless $cmd;
	return join("\0", @{$cmd}) eq join("\0", @{$rec->{'cmdline'}});
}

sub kill_tree {
	my ($rec, $opt) = @_;
	my $pid = $rec->{'pid'};
	my $target = ($rec->{'pgid'} // 0) == $pid ? -$pid : $pid;
	kill 'TERM', $target;
	my $deadline = time + $opt->{'grace'};
	while (time < $deadline) {
		my $alive = $target < 0 ? kill(0, $target) : alive($pid);
		last unless $alive;
		select undef, undef, undef, 0.2;
	}
	my $left = $target < 0 ? kill(0, $target) : alive($pid);
	kill 'KILL', $target if $left;
	return $target < 0 ? 'group' : 'pid';
}

# Ledger candidates: recorded pids still running whose owner is gone. Returns a
# list of reap records with reason 'ledger:<kind>' and how => 'ledger'.
sub ledger_candidates {
	my ($opt) = @_;
	my @out;
	return \@out unless defined &ProcessLedger::entries;
	my $base = $opt->{'ledger_dir'} || ProcessLedger::dir();
	for my $rec (@{ ProcessLedger::entries($base) }) {
		my $pid = $rec->{'pid'};
		next unless alive($pid) && $pid != $$;
		my $owner = $rec->{'owner'};
		next if defined $owner && $owner == $$;
		next if defined $owner && alive($owner);
		my $age = time() - ($rec->{'started'} // time());
		next if $age < $opt->{'min_age'};
		my $ident = ProcessLedger::proc_identity($pid, $opt->{'proc_root'});
		next unless $ident;
		next unless defined $rec->{'start_ticks'} && $ident->{'start_ticks'} == $rec->{'start_ticks'};
		next unless join("\0", @{ $ident->{'cmdline'} || [] }) eq join("\0", @{ $rec->{'cmdline'} || [] });
		my $stat = read_stat($opt->{'proc_root'}, $pid) or next;
		next if ($stat->{'state'} // '') eq 'Z';
		next if protected_cmd($ident->{'cmdline'});
		push @out, {
			pid         => $pid,
			ppid        => $stat->{'ppid'},
			pgid        => $stat->{'pgid'},
			start_ticks => $ident->{'start_ticks'},
			age_s       => $age,
			cmdline     => $ident->{'cmdline'},
			cwd         => read_cwd($opt->{'proc_root'}, $pid),
			reason      => 'ledger:' . ($rec->{'kind'} // 'child'),
			from_ledger => 1,
		};
	}
	return \@out;
}

sub usage {
	print <<'USAGE';
usage: orphan_reaper.pl [--dry-run] [--json] [--min-age SECONDS] [--max-age SECONDS]
                        [--grace SECONDS] [--proc-root DIR] [--ledger-dir DIR] [--verbose]
USAGE
}

sub main {
	my (@argv) = @_;
	my %opt = (
		'proc_root'  => '/proc',
		'min_age'    => 600,
		'max_age'    => 0,
		'grace'      => 5,
		'dry_run'    => 0,
		'json'       => 0,
		'verbose'    => 0,
		'ledger_dir' => undef,
	);
	GetOptions(
		'dry-run'    => \$opt{'dry_run'},
		'json'       => \$opt{'json'},
		'min-age=i'  => \$opt{'min_age'},
		'max-age=i'  => \$opt{'max_age'},
		'grace=i'    => \$opt{'grace'},
		'proc-root=s' => \$opt{'proc_root'},
		'ledger-dir=s' => \$opt{'ledger_dir'},
		'verbose'    => \$opt{'verbose'},
		'help|?'     => sub { usage(); exit 0 },
	) or do { print STDERR usage(); return 2 };

	if ($opt{'min_age'} < 0 || $opt{'max_age'} < 0 || $opt{'grace'} < 0) {
		print STDERR "orphan_reaper: ages and grace cannot be negative\n";
		return 2;
	}
	unless (-d $opt{'proc_root'}) {
		print STDERR "orphan_reaper: no proc root at $opt{'proc_root'}\n";
		return 2;
	}

	my $records = scan($opt{'proc_root'});
	my %seen;
	my (@reap, $kept);
	for my $rec (@{$records}) {
		my $why = reap_reason($rec, \%opt);
		next unless defined $why;
		next if $seen{ $rec->{'pid'} }++;
		push @reap, { %$rec, 'reason' => $why };
	}
	for my $rec (@{ ledger_candidates(\%opt) }) {
		next if $seen{ $rec->{'pid'} }++;
		push @reap, $rec;
	}
	$kept = scalar(@{$records}) - scalar(@reap);

	my $reaped = 0;
	my $stale  = 0;
	for my $rec (@reap) {
		unless (still_same($rec, $opt{'proc_root'})) { $stale++; next }
		if ($opt{'dry_run'} || $opt{'verbose'}) {
			printf "  pid %d (%s, %ds old, pgid %d, ppid %d): %s\n",
				$rec->{'pid'}, $rec->{'reason'}, int($rec->{'age_s'} // 0),
				$rec->{'pgid'} // 0, $rec->{'ppid'} // 0,
				join(' ', @{ $rec->{'cmdline'} || [] });
		}
		next if $opt{'dry_run'};
		my $how = kill_tree($rec, \%opt);
		$reaped++;
		printf "  pid %d (%s): TERM+KILL on %s\n", $rec->{'pid'}, $rec->{'reason'}, $how
			if $opt{'verbose'};
	}

	if ($opt{'json'}) {
		my $json = JSON::PP->new->canonical;
		print $json->encode({
			dry_run => $opt{'dry_run'} ? 1 : 0,
			candidates => scalar(@reap),
			reaped => $reaped,
			skipped => $kept + $stale,
			reaps => [ map {
				{ pid => $_->{'pid'}, reason => $_->{'reason'},
				  cmdline => $_->{'cmdline'}, age_s => int($_->{'age_s'} // 0) }
			} @reap ],
		}), "\n";
		return 0;
	}
	if ($opt{'dry_run'}) {
		printf "orphan_reaper: dry run - would reap %d, skipped %d\n",
			scalar(@reap) - $stale, $kept + $stale;
	}
	else {
		printf "orphan_reaper: reaped %d, skipped %d\n", $reaped, $kept + $stale;
	}
	return 0;
}

exit(main(@ARGV)) unless caller;

1;
