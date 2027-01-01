package JawnOS::Platform::Process;

# Process identity, state, process-group and machine-load reads behind one
# interface, so the master, the parent guard, the subprocessor reaper, the BLE
# guard and the request-side monitors stop reading /proc in a dozen places.
#
# Linux reads /proc directly. Windows reads the same facts from `tasklist` and
# `Get-CimInstance` (see the Windows section at the bottom), lazily, so a Unix
# box never loads a Win32 module and never runs a Windows command; liveness is
# the exception, because it is asked per pid on a hot loop: a direct
# OpenProcess/GetExitCodeProcess handle query, with the snapshot as fallback.
# macOS
# (ps/sysctl) still lands in its roadmap phase: docs/platform-roadmap.md P2.
#
# A platform that cannot answer gives the empty answer instead of dying ('' or
# undef or an empty list), which is what those callers already do when a read
# fails. That convention holds on every platform: Windows never throws just
# because powershell.exe is missing.
#
# A pid is accepted only as digits. Nothing here starts a process, and only
# signal() and kill_tree() have a side effect.

use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(
	pid_exists state running same_process start_time command_line
	cpu_ticks descendants parse_stat signal release_listeners
	comm ppid pgrp cwd exe environ rss_kib
	table tree kill_tree ppid_closure
	jobs_dir job_mark_file job_mark_write job_mark_forget job_record job_managed
	meminfo uptime loadavg cpu_times
	parse_tasklist parse_cim parse_windows_os parse_windows_cpu
	cim_epoch windows_rows windows_snapshot windows_os windows_signal
	windows_pid_exists reset_cache
	_win_exit_alive _win_open_state
);

# The /proc mount. Tests point this at a fixture tree; nothing else changes it.
our $PROC_ROOT = '/proc';

# The Windows snapshot cache: seconds a tasklist/CIM read stays usable. A
# Monitor poll is two seconds apart and calls table() once, but the field reads
# (comm, rss_kib, start_time) call back into the seam per pid; without the cache
# each of those would enumerate every process again. A pid the snapshot does not
# have may make pid_exists() refresh (a child may have just started), but only
# once per $REFRESH_INTERVAL; every other read keeps the cache. reset_cache() is
# the documented way to force a fresh read unconditionally (tests).
our $CACHE_TTL = 5;
our %CACHE;

# How long a forced liveness refresh must wait: a fresh tasklist + CIM read
# costs seconds on a Windows box, and the master's reaper asks about every
# tracked pid on its run, so a dead record would otherwise cost one full
# snapshot each. One forced refresh per interval; the absent pids after it read
# the snapshot that refresh left behind. A present pid never forces. The
# interval lives in %CACHE, so reset_cache() clears both.
our $REFRESH_INTERVAL = 1;

# Test clock: when set, the refresh interval and the snapshot TTL are measured
# against it instead of time(). Nothing in a house sets it.
our $NOW;

# Test hook: when set, answers a Windows command instead of starting it, so the
# parsers and the empty-answer paths run on Linux. Nothing in a house sets it.
our $RUN;

sub _now { return defined $NOW ? $NOW : time() }

sub _proc_path {
	my ($name) = @_;
	return "$PROC_ROOT/$name";
}

# The process state letter from /proc/<pid>/stat (S, R, Z, ...), or '' when it
# cannot be read. The second field is "(comm)", which can hold spaces and
# parentheses, so cut through its closing paren first.
#
# rss is field 24 in pages (the Monitor's `r`), and it is reported here rather
# than recomputed because that is exactly the number the process viewer shows.
sub parse_stat {
	my ($line) = @_;
	return undef unless defined $line;
	my $open = index($line, '(');
	my $close = rindex($line, ')');
	return undef if $open < 0 || $close < $open;
	my @field = split ' ', substr($line, $close + 2);
	return {
		comm  => substr($line, $open + 1, $close - $open - 1),
		state => $field[0],
		ppid  => $field[1],
		pgrp  => $field[2],
		utime => $field[11],
		stime => $field[12],
		start => $field[19],   # field 22; field 3 is state, so it is index 19
		rss   => $field[21],   # field 24, in pages
	};
}

sub _is_pid {
	my ($pid) = @_;
	return (defined $pid && $pid =~ /^[0-9]+$/) ? 1 : 0;
}

sub _stat_line {
	my ($pid) = @_;
	return undef unless _is_pid($pid);
	open(my $fh, '<', _proc_path("$pid/stat")) or return undef;
	my $line = <$fh>;
	close $fh;
	return $line;
}

# A /proc/<pid>/ field read as a whole file with NULs turned into spaces, or ''
# when it cannot be read. command_line, environ and their kin all have this
# shape: a caller's name test is simply skipped rather than run against nothing.
sub _nul_joined {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	$text = '' unless defined $text;
	$text =~ s/\0/ /g;
	return $text;
}

# The process name from stat, or '' when it cannot be read.
sub comm {
	my ($pid) = @_;
	return _win_field($pid, 'comm') if $^O eq 'MSWin32';
	my $stat = parse_stat(_stat_line($pid));
	return (defined $stat && defined $stat->{'comm'}) ? $stat->{'comm'} : '';
}

# The process state from /proc/<pid>/stat, or '' when it cannot be read.
sub state {
	my ($pid) = @_;
	return _win_field($pid, 'state') if $^O eq 'MSWin32';
	my $stat = parse_stat(_stat_line($pid));
	return (defined $stat && defined $stat->{'state'}) ? $stat->{'state'} : '';
}

# The parent pid, or '' when it cannot be read.
sub ppid {
	my ($pid) = @_;
	return _win_field($pid, 'ppid') if $^O eq 'MSWin32';
	my $stat = parse_stat(_stat_line($pid));
	return (defined $stat && defined $stat->{'ppid'}) ? $stat->{'ppid'} : '';
}

# The process group, or '' when it cannot be read.
sub pgrp {
	my ($pid) = @_;
	return _win_field($pid, 'pgrp') if $^O eq 'MSWin32';
	my $stat = parse_stat(_stat_line($pid));
	return (defined $stat && defined $stat->{'pgrp'}) ? $stat->{'pgrp'} : '';
}

# Exists and can be signalled. A killed child stays visible to kill(0) until its
# parent reaps it, so this is the "the number is still taken" test, not the
# "the process is working" test.
sub pid_exists {
	my ($pid) = @_;
	return 0 unless _is_pid($pid);
	return windows_pid_exists($pid) if $^O eq 'MSWin32';
	return kill(0, $pid) ? 1 : 0;
}

# Exists and is not a zombie. This is the right test for a supervisor: a killed
# child is not working just because its pid answers.
#
# Read the state before asking kill(0), not after. With the existence probe
# first, a process reaped between the two questions left an unreadable state,
# which is not a zombie letter, and a pid that was already gone came back
# "running": the ~200ms flake in t/227's kill-tree block under load. Reaping is
# final, so the state read first settles it.
sub running {
	my ($pid) = @_;
	# pid 0 addresses the caller's own process group, so `kill(0, 0)` answers
	# yes for it: a value that cannot name a process is not a running one.
	return 0 unless defined $pid && $pid =~ /\A[0-9]+\z/ && $pid > 0;
	# Windows has no zombie state to detect: a pid is in the snapshot and
	# answers CIM, or it is gone. Nothing lingers the way a POSIX zombie does.
	return pid_exists($pid) if $^O eq 'MSWin32';
	return 0 unless _is_pid($pid);
	my $state = state($pid);
	if ($state ne '') {
		return 0 if $state eq 'Z' || $state eq 'X' || $state eq 'x';
		return 1;
	}
	# No state to read. A platform without /proc still has kill(0) as its
	# liveness answer; a pid reaped before this probe does not answer it.
	return pid_exists($pid) ? 1 : 0;
}

# /proc/<pid>/stat's start time (field 22). It identifies the process rather
# than its name: a recycled pid starts later, so the token is what tells them
# apart. '' when the platform cannot supply one.
sub start_time {
	my ($pid) = @_;
	return _win_field($pid, 'start') if $^O eq 'MSWin32';
	my $stat = parse_stat(_stat_line($pid));
	return (defined $stat && defined $stat->{'start'}) ? $stat->{'start'} : '';
}

# The pid is running and, where a start token was captured, is still the same
# process rather than an unrelated one that inherited the number. An empty
# token means no identity was captured, so liveness alone decides.
sub same_process {
	my ($pid, $start) = @_;
	return 0 unless running($pid);
	return 1 unless defined $start && length $start;
	my $now = start_time($pid);
	return ($now ne '' && $now eq $start) ? 1 : 0;
}

# The command line with NUL separators turned into spaces, or '' when it cannot
# be read. A platform without /proc returns '' so a caller's name test is simply
# skipped rather than run against nothing.
sub command_line {
	my ($pid) = @_;
	return '' unless _is_pid($pid);
	return _win_field($pid, 'cmdline') if $^O eq 'MSWin32';
	return _nul_joined(_proc_path("$pid/cmdline"));
}

# The environment with NUL separators turned into spaces, or '' when it cannot
# be read. Same shape as command_line: a name test sees nothing rather than
# dying on a platform that does not expose its processes.
sub environ {
	my ($pid) = @_;
	# Windows does not let one process read another's environment. P1
	# condition 2: identity comes from the command line or JAWNOS_TREE, so a
	# caller's name test is skipped rather than run against a made-up value.
	return '' if $^O eq 'MSWin32';
	return '' unless _is_pid($pid);
	return _nul_joined(_proc_path("$pid/environ"));
}

# Where the process is working, '' when it cannot be read (another user, or no
# /proc). readlink on /proc/<pid>/cwd is the same answer the process monitor and
# the BLE guard compare against their own root.
sub cwd {
	my ($pid) = @_;
	# Windows does not expose another process's working directory cheaply. P1
	# condition 2 says identity comes from the command line or JAWNOS_TREE, not
	# a cwd trick, so this stays empty instead of guessing.
	return '' if $^O eq 'MSWin32';
	return '' unless _is_pid($pid);
	my $path = readlink(_proc_path("$pid/cwd"));
	return defined $path ? $path : '';
}

# The executable, '' when it cannot be read. A deleted binary comes back with
# the kernel's " (deleted)" suffix; that is left on, since it is what the kernel
# reports.
sub exe {
	my ($pid) = @_;
	return _win_field($pid, 'exe') if $^O eq 'MSWin32';
	return '' unless _is_pid($pid);
	my $path = readlink(_proc_path("$pid/exe"));
	return defined $path ? $path : '';
}

# utime + stime in clock ticks, or undef when the platform cannot read them.
# CLK_TCK is 100 on Linux and Android; a caller comparing a delta to a core
# divides by its own hz, as JawnOS::Ble::Guard::cpu_hog does.
sub cpu_ticks {
	my ($pid) = @_;
	if ($^O eq 'MSWin32') {
		my $row = _win_row($pid);
		return undef unless $row;
		return undef unless defined $row->{'utime'} && defined $row->{'stime'};
		return $row->{'utime'} + $row->{'stime'};
	}
	my $stat = parse_stat(_stat_line($pid));
	return undef unless $stat;
	return undef unless defined $stat->{'utime'} && defined $stat->{'stime'};
	return $stat->{'utime'} + $stat->{'stime'};
}

# Resident memory in KiB from /proc/<pid>/status, or undef when it cannot be
# read. The Monitor graph uses stat's rss (pages) instead; this is the value the
# worker-memory log prints, and it keeps its old unit and its old "?" on doubt.
sub rss_kib {
	my ($pid) = @_;
	if ($^O eq 'MSWin32') {
		my $row = _win_row($pid);
		return undef unless $row;
		return $row->{'rss'} * 4;   # pages of 4096 bytes; *4 is KiB
	}
	return undef unless _is_pid($pid);
	open(my $fh, '<', _proc_path("$pid/status")) or return undef;
	my $rss;
	while (my $line = <$fh>) {
		if ($line =~ /VmRSS:\s+(\d+)/) {
			$rss = $1;
			last;
		}
	}
	close $fh;
	return $rss;
}

# One pass over /proc, as an arrayref of process records. A record is
#   {pid, ppid, pgrp, state, start, utime, stime, rss, comm, cmdline, cwd, exe}
# where pid is the directory name (a string, as the Monitor has always emitted
# it), rss is stat field 24 in pages, and cmdline is NUL-joined with spaces.
# Entries whose stat cannot be read (another user, a process that just exited)
# are skipped, since nothing else about them is trustworthy.
#
# cwd and exe are read only when asked for (`table(cwd => 1, exe => 1)`); they
# are '' otherwise, the same "cannot tell" a denied read gives. Each is one more
# symlink read per pid, which the monitor's two-second poll does not need.
# On Windows, `cached => 1` answers the snapshot already in hand and never
# starts tasklist or powershell; a polling caller leaves it off to refresh.
sub table {
	my (%opt) = @_;
	return _windows_table(%opt) if $^O eq 'MSWin32';
	my @rows;
	opendir(my $dh, $PROC_ROOT) or return \@rows;
	foreach my $pid (readdir $dh) {
		next unless $pid =~ /^[0-9]+$/;
		my $stat = parse_stat(_stat_line($pid));
		next unless $stat;
		push @rows, {
			pid     => $pid,
			ppid    => $stat->{'ppid'},
			pgrp    => $stat->{'pgrp'},
			state   => $stat->{'state'},
			start   => $stat->{'start'},
			utime   => $stat->{'utime'},
			stime   => $stat->{'stime'},
			rss     => $stat->{'rss'},
			comm    => $stat->{'comm'},
			cmdline => command_line($pid),
			cwd     => $opt{'cwd'} ? cwd($pid) : '',
			exe     => $opt{'exe'} ? exe($pid) : '',
		};
	}
	closedir $dh;
	@rows = sort { $a->{'pid'} cmp $b->{'pid'} } @rows;
	return \@rows;
}

# The pids that descend from $pid through ppid, not including $pid itself. This
# is the ppid closure a kill-tree or a supervisor needs; read from one table()
# pass, so a process that exits mid-scan cannot shift the answer.
sub tree {
	my ($pid) = @_;
	return ppid_closure(table(), $pid);
}

# The closure itself, over rows already read in one pass. Shared by tree() on
# both platforms and called directly by the tests with a Windows fixture, so
# the fixture proves the same code the live tree runs.
sub ppid_closure {
	my ($rows, $pid) = @_;
	my @found;
	return \@found unless _is_pid($pid) && $pid > 1;
	my %children;
	foreach my $row ( @{ $rows || [] } ) {
		push @{ $children{ $row->{'ppid'} } }, $row->{'pid'};
	}
	my @queue = @{ $children{$pid} || [] };
	my %seen;
	while (@queue) {
		my $child = shift @queue;
		next if $seen{$child}++;
		push @found, $child;
		push @queue, @{ $children{$child} || [] };
	}
	return \@found;
}

# Signal $pid and everything under it, children before their parent. Returns how
# many pids accepted the signal (0 when /proc or kill is unavailable). pid 1 and
# non-numeric targets are refused: this is a subtree stop, not a machine stop.
sub kill_tree {
	my ($pid, $sig) = @_;
	return 0 unless _is_pid($pid) && $pid > 1;
	$sig = 'TERM' unless defined $sig;
	my $sent = 0;
	my $children = tree($pid);
	for my $child (reverse @{$children}) {
		$sent++ if signal($sig, $child);
	}
	$sent++ if signal($sig, $pid);
	return $sent;
}

# The pids in $pgid other than $pid itself, skipping zombies. This is the
# wrapper's grandchild scan: a live member of the process group extends its
# ancestor's warranty.
sub descendants {
	my ($pid, $pgid) = @_;
	my @found;
	# Windows has no process groups; a caller's group scan finds nothing and
	# keeps its own rule rather than reading a group that does not exist.
	return \@found if $^O eq 'MSWin32';
	return \@found unless defined $pgid && $pgid =~ /^[0-9]+$/ && $pgid > 1;
	opendir(my $dh, $PROC_ROOT) or return \@found;
	foreach my $entry (readdir $dh) {
		next unless $entry =~ /^[0-9]+$/;
		next if _is_pid($pid) && $entry == $pid;
		my $stat = parse_stat(_stat_line($entry));
		next unless $stat;
		next if defined $stat->{'state'} && $stat->{'state'} eq 'Z';
		push @found, $entry if defined $stat->{'pgrp'} && $stat->{'pgrp'} == $pgid;
	}
	closedir $dh;
	return \@found;
}

# Send a signal to a pid or a negative process group, returning what kill()
# returns. Windows has no signals; both TERM and KILL terminate the process
# through TerminateProcess, which is what taskkill /F invokes. The Windows
# branch refuses pid < 8 (System, the registry writer and the idle process)
# and any non-numeric target.
sub signal {
	my ($sig, $target) = @_;
	return 0 unless defined $sig && defined $target;
	return windows_signal($target) if $^O eq 'MSWin32';
	return kill($sig, $target);
}

# MemTotal and MemAvailable in KiB, 0 when /proc/meminfo is unavailable (as the
# Monitor has always shown them).
# ------------------------------------------------------------ child  sockets
#
# A child the tree forks must not keep the tree's listening sockets. Mojo
# clears close-on-exec on its listener so prefork workers can inherit it, and a
# child that only forks (a subprocessor job) keeps the descriptor even without
# exec. On 2026-11-15 a 9.8 GB flash run through `sudo` from a request worker
# kept the 45545 listener: the master stopped for a git update, the port stayed
# open, and every browser connect queued in a backlog no process ever accepted.
# The supervisor's bare connect read that as "jawn is up", so the tree stayed
# down for 18 minutes until the flash finished.
#
# release_listeners() closes only the descriptors this process is accepting on,
# in the child. A server about to bind its own listener opens it after this
# call; a prefork worker, which must accept, never calls it. The identity is the
# socket's inode in /proc/self/net/tcp in LISTEN state, so no descriptor has to
# be duplicated or reinterpreted. A platform without /proc (macOS) is the empty
# answer, the same convention as every other read here.

sub _open_fds {
	my @fd;
	if (opendir(my $dh, _proc_path('self/fd'))) {
		# The listing's own descriptor is not one of the caller's, and reading
		# /proc/self/fd shows it. A caller that closed the lowest number would
		# otherwise find its own directory handle in the answer.
		my $self = fileno $dh;
		@fd = grep { /^\d+$/ && $_ != $self } readdir $dh;
		closedir $dh;
	}
	return sort { $a <=> $b } @fd;
}

# Inodes of the sockets in LISTEN state in this process's network namespace.
sub _listening_inodes {
	my %inode;
	foreach my $file ('net/tcp', 'net/tcp6') {
		open(my $fh, '<', _proc_path("self/$file")) or next;
		my $header = <$fh>;
		while (my $line = <$fh>) {
			my @field = split ' ', $line;
			next unless @field >= 10 && defined $field[3] && $field[3] eq '0A';
			$inode{$field[9]} = 1;
		}
		close $fh;
	}
	return \%inode;
}

sub release_listeners {
	return 0 if $^O eq 'MSWin32';
	require POSIX;
	my $listening = _listening_inodes();
	return 0 unless scalar keys %{$listening};
	my $closed = 0;
	foreach my $fd (_open_fds()) {
		next if $fd <= 2;
		my $target = readlink(_proc_path("self/fd/$fd"));
		next unless defined $target && $target =~ /^socket:\[(\d+)\]$/;
		next unless $listening->{$1};
		eval { POSIX::close($fd) };
		$closed++;
	}
	return $closed;
}

# --------------------------------------------------------------- managed jobs
#
# The ledger the reaper keeps (%subprocesses) lives in the master's memory, so
# a killer or a supervisor running while the tree is down has nothing to ask.
# Each child therefore leaves a file naming itself: pid, /proc start token,
# warranty moment (0 = no deadline) and name.
#
# That is the difference the house needs. A long-lived child the tree started
# on purpose, still inside its warranty (a flash, a render, a tunnel holder), is
# a managed job: not a wedged script, and not something a stop may kill. A
# process with no mark, a mark whose start token no longer matches (the pid was
# reused), or one whose warranty has run out is unmanaged - the reaper's or the
# killer's business.
#
# A SIGKILLed job leaves a stale mark; it is forgotten when read, so the cost is
# one file rather than a growing directory.

# Tests point this at a fixture; nothing in a house sets it.
our $JOBS_DIR;

sub jobs_dir {
	return $JOBS_DIR if defined $JOBS_DIR && length $JOBS_DIR;
	require JawnOS::Platform::Paths;
	return JawnOS::Platform::Paths::data_dir() . '/jobs';
}

sub job_mark_file {
	my ($pid) = @_;
	return '' unless _is_pid($pid);
	return jobs_dir() . "/$pid.job";
}

sub job_mark_write {
	my ($pid, %opt) = @_;
	my $file = job_mark_file($pid);
	return 0 unless length $file;
	my $dir = jobs_dir();
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
		return 0 unless -d $dir;
	}
	my $name = defined $opt{'name'} ? $opt{'name'} : '';
	$name =~ s/[\t\r\n]+/ /g;
	my $start = defined $opt{'start'} ? $opt{'start'} : '';
	my $until = (defined $opt{'until'} && $opt{'until'} =~ /^\d+$/) ? $opt{'until'} : 0;
	open(my $fh, '>', $file) or return 0;
	print {$fh} join("\t", $pid, $start, $until, $name) . "\n";
	close $fh;
	_job_sweep();
	return 1;
}

# A job killed with SIGKILL never reaches its own cleanup, so the next write
# sweeps the directory - once a minute, so a spawn-heavy pass pays one readdir.
# A mark whose process is gone or whose pid was reused is deleted; a live one is
# left alone even past its warranty (job_managed, not the file, decides that).
# $JOB_SWEEP_AT is a test seam; nothing in a house sets it.
our $JOB_SWEEP_AT = 0;

sub _job_sweep {
	my $now = time();
	return if $now - $JOB_SWEEP_AT < 60;
	$JOB_SWEEP_AT = $now;
	my $dir = jobs_dir();
	opendir(my $dh, $dir) or return;
	my @entries = grep { /^\d+\.job$/ } readdir $dh;
	closedir $dh;
	foreach my $entry (@entries) {
		(my $pid = $entry) =~ s/\.job$//;
		my $record = job_record($pid);
		if (!$record || !same_process($pid, $record->{'start_ticks'})) {
			unlink("$dir/$entry");
		}
	}
}

sub job_mark_forget {
	my ($pid) = @_;
	my $file = job_mark_file($pid);
	return 0 unless length $file && -e $file;
	return unlink($file) ? 1 : 0;
}

sub job_record {
	my ($pid) = @_;
	my $file = job_mark_file($pid);
	return undef unless length $file && -f $file;
	open(my $fh, '<', $file) or return undef;
	my $line = <$fh>;
	close $fh;
	return undef unless defined $line;
	chomp $line;
	my ($recorded, $start, $until, $name) = split /\t/, $line, 4;
	return undef unless defined $recorded && $recorded eq $pid;
	return {
		pid => $pid,
		start_ticks => defined $start ? $start : '',
		until => (defined $until && $until =~ /^\d+$/) ? $until : 0,
		name => defined $name ? $name : '',
	};
}

# The job is managed while the process is still the one that wrote the mark and
# its warranty has not run out. 0 is no deadline (a resident loop, a server or a
# tunnel holder) and is never expired. An overdue job is not managed: the reaper
# owns it, so a port it still holds is a wedge.
sub job_managed {
	my ($pid, %opt) = @_;
	my $record = job_record($pid);
	return undef unless $record;
	unless (same_process($pid, $record->{'start_ticks'})) {
		job_mark_forget($pid);
		return undef;
	}
	my $now = defined $opt{'now'} ? $opt{'now'} : time() * 1000;
	my $until = $record->{'until'};
	return undef if $until > 0 && $now >= $until;
	return $record;
}

sub meminfo {
	return _windows_meminfo() if $^O eq 'MSWin32';
	my %info = (total => 0, available => 0);
	open(my $fh, '<', _proc_path('meminfo')) or return \%info;
	while (my $line = <$fh>) {
		$info{'total'} = $1 if $line =~ /^MemTotal:\s+(\d+)/;
		$info{'available'} = $1 if $line =~ /^MemAvailable:\s+(\d+)/;
		last if $info{'total'} && $info{'available'};
	}
	close $fh;
	return \%info;
}

# Seconds since boot as a string, or undef when the platform denies it (Android
# denies /proc/uptime to apps, and the Monitor shows an unknown age there).
sub uptime {
	my (%opt) = @_;
	if ($^O eq 'MSWin32') {
		my $tick = _win_tick_uptime();
		return $tick if defined $tick;
		return undef if $opt{'cached'};
		return _windows_uptime();
	}
	open(my $fh, '<', _proc_path('uptime')) or return undef;
	my $line = <$fh>;
	close $fh;
	return (defined $line && $line =~ /^([\d.]+)/) ? $1 : undef;
}

# The three load averages as one space-separated string, '' when unavailable.
sub loadavg {
	# Windows has no load average: no API this seam can read exposes one, and
	# the Monitor shows nothing rather than a made-up number.
	return '' if $^O eq 'MSWin32';
	open(my $fh, '<', _proc_path('loadavg')) or return '';
	my $line = <$fh>;
	close $fh;
	return (defined $line && $line =~ /^([\d.]+ [\d.]+ [\d.]+)/) ? $1 : '';
}

# Per-core cumulative jiffies as [{t => total, i => idle + iowait}, ...]. The
# aggregate `cpu` line is skipped, so the caller gets one entry per core and
# diffs them in the browser. An unavailable file is an empty list.
sub cpu_times {
	return _windows_cpu_times() if $^O eq 'MSWin32';
	my @cpus;
	open(my $fh, '<', _proc_path('stat')) or return \@cpus;
	while (my $line = <$fh>) {
		next if $line =~ /^cpu\s/;
		last unless $line =~ /^cpu(\d+)\s+(.*)$/;
		my @v = split ' ', $2;
		my $idle = ($v[3] // 0) + ($v[4] // 0);
		my $total = 0;
		$total += ($_ // 0) for @v;
		push @cpus, { t => $total, i => $idle };
	}
	close $fh;
	return \@cpus;
}

# ------------------------------------------------------------------ Windows
#
# Windows has no /proc. Every sub above reaches this section only through a
# `$^O eq 'MSWin32'` branch, so a Unix box never runs a Windows command and
# never loads a Win32 module. The two commands below supply every read except
# liveness: a snapshot costs seconds, and the reaper asks about each tracked pid
# on every run, so windows_pid_exists() opens the pid's own handle through
# Win32::API instead and only falls back to the snapshot when it cannot bind.
#
#   tasklist /FO CSV /NH          Image Name, PID, Session Name, Session# and
#                                 Mem Usage in KB - the name and the size
#   Get-CimInstance Win32_Process ParentProcessId, CommandLine, ExecutablePath,
#                                 CreationDate, kernel/user 100ns time and the
#                                 working set
#
# wmic is deliberately not used: it is removed from recent Windows 11 builds.
# Commands run through open($fh, '-|', @argv), list form, so no shell parses an
# argument. A missing or refusing command answers ''; every public sub then
# returns the same empty answer it already returns on a failed /proc read.
#
# Units are chosen so the existing consumers need no change:
#   rss         = WorkingSetSize / 4096, in pages, because monitor.js does
#                 r * 4 for KiB (tasklist's KB is the fallback)
#   utime/stime = the 100ns counters / 100,000, i.e. 100 Hz ticks like Linux
#   start       = (CreationDate - LastBootUpTime) in 0.01s, i.e. 100 Hz ticks
#                 since boot, because manager_misc.pm computes the age as
#                 uptime - start/100
#   state       = 'R' for a row in the snapshot; Windows has no zombie to
#                 report, and callers only special-case Z/X
#   pgrp        = 0; Windows has no process groups and descendants() is []

my $PS = 'powershell.exe';

# Emit UTC, culture-free timestamps and UTF-8, so a non-ASCII command line and
# a fixed date format survive both the pipe and the locale.
my $CIM_PROCESS = q<[Console]::OutputEncoding=[Text.Encoding]::UTF8; >
	. q<Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,CommandLine,ExecutablePath,>
	. q<@{Name='CreationDate';Expression={if ($_.CreationDate) { $_.CreationDate.ToUniversalTime().ToString('yyyyMMddHHmmss.ffffff') } else { '' }}},>
	. q<KernelModeTime,UserModeTime,WorkingSetSize | ConvertTo-Csv -NoTypeInformation>;

my $CIM_OS = q<[Console]::OutputEncoding=[Text.Encoding]::UTF8; >
	. q<Get-CimInstance Win32_OperatingSystem | Select-Object >
	. q<@{Name='LastBootUpTime';Expression={if ($_.LastBootUpTime) { $_.LastBootUpTime.ToUniversalTime().ToString('yyyyMMddHHmmss.ffffff') } else { '' }}},>
	. q<TotalVisibleMemorySize,FreePhysicalMemory | ConvertTo-Csv -NoTypeInformation>;

my $CIM_CPU = q<[Console]::OutputEncoding=[Text.Encoding]::UTF8; >
	. q<Get-CimInstance Win32_PerfRawData_PerfOS_Processor | >
	. q<Select-Object Name,Timestamp_Sys100NS,PercentIdleTime | ConvertTo-Csv -NoTypeInformation>;

# A Windows command's stdout as text, or '' when it cannot run. The list form
# hands the argument vector to CreateProcess as-is.
sub _capture {
	my (@argv) = @_;
	return '' unless @argv;
	if ($RUN) {
		my $text = eval { $RUN->(@argv) };
		return defined $text ? $text : '';
	}
	open(my $fh, '-|', @argv) or return '';
	# The PowerShell commands set their console encoding to UTF-8; tasklist
	# writes the OEM codepage, so it is left as bytes rather than decoded as
	# something it is not.
	binmode($fh, ':encoding(UTF-8)') if $^O eq 'MSWin32' && $argv[0] eq $PS;
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

# CSV rows as arrays of fields: enough of RFC 4180 for ConvertTo-Csv and
# tasklist. Every field may be quoted, a quote inside one is doubled, and a
# quoted field may hold commas and newlines.
sub _csv_rows {
	my ($text) = @_;
	my @rows;
	return \@rows unless defined $text && length $text;
	$text =~ s/^\x{FEFF}//;   # a UTF-8 BOM from a redirected pipe
	my @field;
	my $field = '';
	my $quoted = 0;
	my $len = length $text;
	for (my $i = 0; $i < $len; $i++) {
		my $ch = substr($text, $i, 1);
		if ($quoted) {
			if ($ch eq '"') {
				if (substr($text, $i + 1, 1) eq '"') { $field .= '"'; $i++ }
				else { $quoted = 0 }
			}
			else { $field .= $ch }
			next;
		}
		if ($ch eq '"') { $quoted = 1 }
		elsif ($ch eq ',') { push @field, $field; $field = '' }
		elsif ($ch eq "\r") { }   # ConvertTo-Csv ends its lines CRLF
		elsif ($ch eq "\n") {
			push @field, $field;
			push @rows, [@field];
			@field = ();
			$field = '';
		}
		else { $field .= $ch }
	}
	push @field, $field if length $field || @field;
	push @rows, [@field] if @field;
	return \@rows;
}

# The digits in a Windows number string, as a number, or undef. tasklist writes
# '123,456 K' and CIM writes a bare integer; a missing value is 'N/A' or ''.
sub _digits {
	my ($value) = @_;
	return undef unless defined $value;
	my $digits = $value;
	$digits =~ s/[^0-9]//g;
	return undef unless length $digits;
	return $digits + 0;
}

# The last component of a Windows path, for an image name CIM knows but
# tasklist did not list.
sub _basename {
	my ($path) = @_;
	return '' unless defined $path && length $path;
	$path =~ s{.*[\\/]}{};
	return $path;
}

# One CSV field by column name, '' when the column is absent or the field
# empty.
sub _field {
	my ($row, $at, $name) = @_;
	return '' unless exists $at->{$name};
	my $value = $row->[ $at->{$name} ];
	return defined $value ? $value : '';
}

# A CIM timestamp as UTC epoch seconds, fraction included, or undef. The
# PowerShell above formats CreationDate and LastBootUpTime as
# ToUniversalTime().ToString('yyyyMMddHHmmss.ffffff'), so both sides are UTC
# and the machine's date order never enters.
sub cim_epoch {
	my ($stamp) = @_;
	return undef unless defined $stamp;
	return undef unless $stamp =~ /^([0-9]{4})([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{2})(?:\.([0-9]+))?$/;
	my ($year, $mon, $day, $hour, $min, $sec, $frac) = ($1, $2, $3, $4, $5, $6, $7);
	require Time::Local;
	my $epoch = eval { Time::Local::timegm($sec, $min, $hour, $day, $mon - 1, $year) };
	return undef unless defined $epoch;
	$epoch += "0.$frac" if defined $frac && length $frac;
	return $epoch;
}

# tasklist /FO CSV /NH, keyed by pid: comm is the Image Name, mem_kib the Mem
# Usage with its thousands separator removed. A row that is not five CSV
# fields is an INFO line, not a process.
sub parse_tasklist {
	my ($text) = @_;
	my %by;
	foreach my $row ( @{ _csv_rows($text) } ) {
		next unless @{$row} >= 5;
		my ($image, $pid, $session, $session_no, $mem) = @{$row};
		next unless _is_pid($pid);
		$by{$pid} = {
			comm       => $image,
			session    => $session,
			session_no => $session_no,
			mem_kib    => _digits($mem),
		};
	}
	return \%by;
}

# Get-CimInstance Win32_Process CSV, keyed by pid. Counters stay in their raw
# 100ns units here; windows_rows() converts them once, for every consumer.
sub parse_cim {
	my ($text) = @_;
	my $rows = _csv_rows($text);
	my $header = shift @{$rows};
	return {} unless $header && @{$header};
	my %at;
	$at{ lc $header->[$_] } = $_ for 0 .. $#{$header};
	return {} unless exists $at{'processid'};
	my %by;
	foreach my $row (@{$rows}) {
		my $pid = $row->[ $at{'processid'} ];
		next unless _is_pid($pid);
		my $ppid = exists $at{'parentprocessid'} ? $row->[ $at{'parentprocessid'} ] : undef;
		$by{$pid} = {
			ppid    => (defined $ppid && $ppid =~ /^[0-9]+$/) ? $ppid + 0 : undef,
			cmdline => _field($row, \%at, 'commandline'),
			exe     => _field($row, \%at, 'executablepath'),
			created => _field($row, \%at, 'creationdate'),
			kernel  => _digits(_field($row, \%at, 'kernelmodetime')),
			user    => _digits(_field($row, \%at, 'usermodetime')),
			ws      => _digits(_field($row, \%at, 'workingsetsize')),
		};
	}
	return \%by;
}

# Win32_OperatingSystem CSV: boot time, and the two memory numbers in KiB
# (TotalVisibleMemorySize and FreePhysicalMemory are already KiB).
sub parse_windows_os {
	my %info = (boot => undef, total => 0, available => 0);
	my $rows = _csv_rows($_[0]);
	my $header = shift @{$rows};
	return \%info unless $header && @{$header};
	my %at;
	$at{ lc $header->[$_] } = $_ for 0 .. $#{$header};
	my $row = $rows->[0];
	return \%info unless $row;
	$info{'boot'} = cim_epoch(_field($row, \%at, 'lastbootuptime'));
	$info{'total'} = _digits(_field($row, \%at, 'totalvisiblememorysize')) || 0;
	$info{'available'} = _digits(_field($row, \%at, 'freephysicalmemory')) || 0;
	return \%info;
}

# Win32_PerfRawData_PerfOS_Processor CSV as [{t => Timestamp_Sys100NS,
# i => PercentIdleTime}, ...], one entry per core in Name order. _Total is
# skipped: monitor.js diffs the cores and computes 1 - di/dt itself.
sub parse_windows_cpu {
	my $rows = _csv_rows($_[0]);
	my $header = shift @{$rows};
	my @cpus;
	return \@cpus unless $header && @{$header};
	my %at;
	$at{ lc $header->[$_] } = $_ for 0 .. $#{$header};
	return \@cpus unless exists $at{'name'}
		&& exists $at{'timestamp_sys100ns'} && exists $at{'percentidletime'};
	my @found;
	foreach my $row (@{$rows}) {
		my $name = $row->[ $at{'name'} ];
		next unless defined $name && $name =~ /^[0-9]+$/;   # skips _Total
		my $t = _digits($row->[ $at{'timestamp_sys100ns'} ]);
		my $i = _digits($row->[ $at{'percentidletime'} ]);
		next unless defined $t && defined $i;
		push @found, [ $name + 0, $t, $i ];
	}
	@found = sort { $a->[0] <=> $b->[0] } @found;
	push @cpus, { t => $_->[1], i => $_->[2] } for @found;
	return \@cpus;
}

# The merge of the two sources into Linux-shaped rows. $boot is the epoch from
# windows_os(); without it start is '' (unknown), never a guess.
sub windows_rows {
	my ($tasklist_text, $cim_text, $boot) = @_;
	my $tl = parse_tasklist($tasklist_text);
	my $cim = parse_cim($cim_text);
	my %pids;
	$pids{$_} = 1 for keys %{$tl}, keys %{$cim};
	my @rows;
	foreach my $pid (sort { $a <=> $b } keys %pids) {
		my $t = $tl->{$pid} || {};
		my $c = $cim->{$pid} || {};
		my $comm = (defined $t->{'comm'} && length $t->{'comm'}) ? $t->{'comm'} : _basename($c->{'exe'});
		my $exe = (defined $c->{'exe'} && length $c->{'exe'}) ? $c->{'exe'} : $comm;
		my $rss = 0;
		if (defined $c->{'ws'} && $c->{'ws'} > 0) { $rss = int($c->{'ws'} / 4096) }
		elsif (defined $t->{'mem_kib'}) { $rss = int($t->{'mem_kib'} / 4) }
		my $start = '';
		if (defined $boot) {
			my $created = cim_epoch($c->{'created'});
			if (defined $created) {
				$start = int(($created - $boot) * 100 + 0.5);
				$start = 0 if $start < 0;   # clock skew between the two queries
			}
		}
		push @rows, {
			pid     => "$pid",
			ppid    => defined $c->{'ppid'} ? $c->{'ppid'} : 0,
			pgrp    => 0,
			state   => 'R',
			start   => $start,
			utime   => defined $c->{'user'} ? int($c->{'user'} / 100000) : 0,
			stime   => defined $c->{'kernel'} ? int($c->{'kernel'} / 100000) : 0,
			rss     => $rss,
			comm    => defined $comm ? $comm : '',
			cmdline => defined $c->{'cmdline'} ? $c->{'cmdline'} : '',
			cwd     => '',
			exe     => defined $exe ? $exe : '',
		};
	}
	return \@rows;
}

# How stale a `cached => 1` read may answer. A request must never start a
# process, but it should not keep showing a snapshot from an hour ago either:
# past this age the read is empty and a polling path refills it. Sixty seconds
# is several times the Monitor's two-second poll and far below the timescale on
# which a running process set visibly changes.
our $CACHED_MAX_AGE = 60;

# The cached snapshot every Windows field read shares. The cache is what keeps
# a Monitor poll to one tasklist and one CIM call rather than one per pid.
# `force => 1` replaces the cache even inside the TTL; only the liveness test
# asks for that, because a child started after the snapshot was taken is not in
# it yet. The field readers (comm, state, start_time, ...) never force: they
# describe a pid the snapshot already has. `cached => 1` is the request-path
# read: it answers the snapshot already in hand (up to $CACHED_MAX_AGE) and
# never starts tasklist or powershell, because those cost seconds on Windows.
sub windows_snapshot {
	my (%opt) = @_;
	my $now = _now();
	my $cached = $CACHE{'snapshot'};
	return $cached->{'rows'}
		if !$opt{'force'} && $cached && ($now - $cached->{'at'}) < $CACHE_TTL;
	if ($opt{'cached'}) {
		return [] unless $cached && ref $cached->{'rows'} eq 'ARRAY';
		return ($now - $cached->{'at'}) < $CACHED_MAX_AGE ? $cached->{'rows'} : [];
	}
	my $tasklist = _capture('tasklist', '/FO', 'CSV', '/NH');
	my $cim = _capture($PS, '-NoProfile', '-NonInteractive', '-Command', $CIM_PROCESS);
	my $os = windows_os();
	my $rows = windows_rows($tasklist, $cim, $os->{'boot'});
	$CACHE{'snapshot'} = { at => $now, rows => $rows };
	return $rows;
}

# The operating-system snapshot: boot time, total and available memory. It is
# cached as well, so uptime() and meminfo() in one poll share a query.
sub windows_os {
	my $now = _now();
	my $cached = $CACHE{'os'};
	return $cached->{'info'} if $cached && ($now - $cached->{'at'}) < $CACHE_TTL;
	my $text = _capture($PS, '-NoProfile', '-NonInteractive', '-Command', $CIM_OS);
	my $info = parse_windows_os($text);
	$CACHE{'os'} = { at => $now, info => $info };
	return $info;
}

sub _windows_table {
	my (%opt) = @_;
	my @rows;
	foreach my $row ( @{ windows_snapshot(cached => $opt{'cached'}) } ) {
		push @rows, {
			%{$row},
			cwd => '',
			exe => $opt{'exe'} ? $row->{'exe'} : '',
		};
	}
	return \@rows;
}

sub _windows_meminfo {
	my $os = windows_os();
	return {
		total     => $os->{'total'} || 0,
		available => $os->{'available'} || 0,
	};
}

# Seconds since boot from GetTickCount64, which is a kernel read rather than a
# process: a request can ask for the uptime without a tasklist/CIM snapshot.
# GetTickCount64 excludes time spent hibernating on some Windows versions, so
# this is a display figure; the CIM boot time remains the fallback when the
# binding is unavailable.
my $WIN_TICK;
my $WIN_TICK_TRIED;

sub _win_tick_uptime {
	return undef unless $^O eq 'MSWin32';
	unless ($WIN_TICK_TRIED) {
		$WIN_TICK_TRIED = 1;
		$WIN_TICK = eval { require Win32::API; Win32::API->new('kernel32', 'GetTickCount64', '', 'Q') } || 0;
	}
	return undef unless $WIN_TICK;
	my $ms = eval { $WIN_TICK->Call() };
	return undef unless defined $ms && "$ms" =~ /^\d+$/;
	return int($ms / 1000);
}

sub _windows_uptime {
	my $os = windows_os();
	return undef unless defined $os->{'boot'};
	my $seconds = int(time() - $os->{'boot'});
	return $seconds < 0 ? 0 : $seconds;
}

sub _windows_cpu_times {
	my $text = _capture($PS, '-NoProfile', '-NonInteractive', '-Command', $CIM_CPU);
	return parse_windows_cpu($text);
}

# TerminateProcess through taskkill /F. Windows has no signals, so TERM and
# KILL are the same request: the process is ended, not asked. Returns 1 only
# when taskkill reports success. pid < 8 is refused because those are System,
# the registry-critical pids and the idle process: stopping them is a machine
# stop.
sub windows_signal {
	my ($target) = @_;
	return 0 unless _is_pid($target);
	return 0 if $target < 8;
	my $pid = open(my $fh, '-|', 'taskkill', '/PID', $target, '/F');
	return 0 unless defined $pid;
	local $/;
	<$fh>;   # drain its message; the exit status is the answer
	close $fh;
	return ($? == 0) ? 1 : 0;
}

# The row for a pid in the cached snapshot only, or undef. Unlike _win_row this
# never triggers a snapshot read: a liveness answer may come from the snapshot
# on hand.
sub _cached_win_row {
	my ($pid) = @_;
	return undef unless _is_pid($pid);
	my $snapshot = $CACHE{'snapshot'};
	return undef unless $snapshot && ref $snapshot->{'rows'} eq 'ARRAY';
	my $wanted = $pid + 0;
	foreach my $row ( @{ $snapshot->{'rows'} } ) {
		return $row if $row->{'pid'} == $wanted;
	}
	return undef;
}

# The Win32 liveness calls, bound once. OpenProcess returns a handle (0 on
# failure), GetExitCodeProcess reports STILL_ACTIVE while the process runs, and
# CloseHandle releases the reference we took: a reaper that opened one handle
# per record per run and never closed it would climb until the machine stopped.
# The binding is attempted once, lazily, and only on Windows; a box that cannot
# bind (no Win32::API, an unusual kernel32) leaves $WIN_LIVENESS undef and the
# snapshot below answers instead.
my $PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
my $STILL_ACTIVE = 259;
my $ERROR_INVALID_PARAMETER = 87;
my $ERROR_ACCESS_DENIED = 5;
my $WIN_LIVENESS;
my $WIN_LIVENESS_TRIED;

sub _win_liveness_api {
	return $WIN_LIVENESS if $WIN_LIVENESS;
	return undef if $WIN_LIVENESS_TRIED;
	$WIN_LIVENESS_TRIED = 1;
	return undef unless $^O eq 'MSWin32';
	# Win32 carries GetLastError, which tells a missing pid (87) from a pid we
	# may not open (5).
	eval { require Win32::API; require Win32; 1 } or return undef;
	my %bind = (
		'OpenProcess'        => [ 'NNN', 'N' ],
		'GetExitCodeProcess' => [ 'NP', 'N' ],
		'CloseHandle'        => [ 'N', 'N' ],
	);
	my %api;
	foreach my $name (sort keys %bind) {
		my $spec = $bind{$name};
		my $call = eval { Win32::API->new('kernel32', $name, $spec->[0], $spec->[1]) };
		return undef unless $call;
		$api{$name} = $call;
	}
	$WIN_LIVENESS = \%api;
	return $WIN_LIVENESS;
}

# The exit code GetExitCodeProcess reports. STILL_ACTIVE is the only code that
# means the process is running: any other code is a process that has ended and
# whose handle we still hold for this one query.
sub _win_exit_alive {
	my ($code) = @_;
	return 0 unless defined $code && $code =~ /^\d+$/;
	return $code == $STILL_ACTIVE ? 1 : 0;
}

# OpenProcess returning 0: the last error decides. 87 (ERROR_INVALID_PARAMETER)
# is the kernel saying there is no such pid. 5 (ERROR_ACCESS_DENIED) is a pid
# that exists and refuses to be opened (a protected process, another user), so
# it is alive. Anything else is not an answer, and undef sends the caller to the
# snapshot: a live process must never be called dead on a guess.
sub _win_open_state {
	my ($errno) = @_;
	return undef unless defined $errno && $errno =~ /^\d+$/;
	return 0 if $errno == $ERROR_INVALID_PARAMETER;
	return 1 if $errno == $ERROR_ACCESS_DENIED;
	return undef;
}

# One handle query: 1 alive, 0 gone, undef when the API could not answer and the
# caller must fall back to the snapshot. This is a few microseconds, where the
# tasklist + Get-CimInstance snapshot measured ~3.8 s on Windows 11.
sub _win_handle_alive {
	my ($pid) = @_;
	return undef unless _is_pid($pid);
	my $api = _win_liveness_api() or return undef;
	my $handle = $api->{'OpenProcess'}->Call($PROCESS_QUERY_LIMITED_INFORMATION, 0, $pid);
	return _win_open_state(Win32::GetLastError()) unless $handle;
	my $code = pack('L', 0);
	my $read = $api->{'GetExitCodeProcess'}->Call($handle, $code);
	$api->{'CloseHandle'}->Call($handle);
	# An open handle already proves the pid exists; a failed code read leaves
	# the answer at alive rather than guessing it dead.
	return 1 unless $read;
	return _win_exit_alive(unpack('L', $code));
}

# The Windows liveness test. One OpenProcess handle query answers it, which is
# what the reaper calls per tracked record. Only when Win32::API cannot bind
# does the snapshot answer: a pid in the cached snapshot is alive with no query,
# an absent one is looked for once more in a freshly read snapshot, and that
# refresh is rate limited (at most one per $REFRESH_INTERVAL) because it costs
# seconds. The direct answer never triggers a refresh.
sub windows_pid_exists {
	my ($pid) = @_;
	return 0 unless _is_pid($pid);
	my $answer = _win_handle_alive($pid);
	return $answer ? 1 : 0 if defined $answer;
	return 1 if _cached_win_row($pid);
	my $now = _now();
	my $last = $CACHE{'forced_at'};
	if (!defined $last || $now - $last >= $REFRESH_INTERVAL) {
		windows_snapshot(force => 1);
		$CACHE{'forced_at'} = $now;
	}
	return _win_row($pid) ? 1 : 0;
}

# The cached snapshot row for a pid, or undef.
sub _win_row {
	my ($pid) = @_;
	return undef unless _is_pid($pid);
	my $wanted = $pid + 0;
	foreach my $row ( @{ windows_snapshot() } ) {
		return $row if $row->{'pid'} == $wanted;
	}
	return undef;
}

sub _win_field {
	my ($pid, $field) = @_;
	my $row = _win_row($pid);
	return '' unless $row;
	my $value = $row->{$field};
	return defined $value ? $value : '';
}

# Drop the cached snapshot and OS reads. Tests use it so a fixture is not
# answered by an earlier live read; nothing in a running house calls it.
sub reset_cache {
	%CACHE = ();
	return 1;
}

# ---- J priority numbers (JPN): the one shared userland policy -------------
#
# J slice 9 gives every thread a JPN 0-99 (band + grade) and a weighted fair
# CPU share from the band weight; the kernel scheduler (kernel/crates/j-core
# src/priority.rs) and this userland mapping use the same table
# (docs/j-kernel.md section 6). These subs are the single source of the numbers:
# the Domain mapping, Process Monitor's payload and its JavaScript all consume
# them instead of carrying their own copy.
#
# Bands: Mechanism / RT 0-9 (16384), Touch 10-19 (4096), Visible 20-29 (2048),
# House 30-39 (1024), Agents 40-49 (256), Batch 50-59 (64), Idle 60-69 (16),
# Deferred 70-79 (4); 80-99 reserved. Weight = base * (10 - grade) / 10, at
# least 1, so a band-10 thread carries 4x a band-30 thread, 16x a band-40
# agent and 64x a band-50 batch worker. nice = -20 + floor(jpn * 39 / 99);
# cgroup cpu.weight is the band weight.
# A touch lease raises the process into 10-19 (Mechanism / RT stays RT),
# holds it to the deadline and decays linearly back to the base JPN over
# JPN_DECAY_MS after the lease expires.
our $JPN_TOUCH_LEASE_MS = 2_000;
our $JPN_DECAY_MS = 1_000;
our @JPN_BANDS = (
	{ name => 'rt',       label => 'Mechanism / RT', start => 0,  end => 9,  base_weight => 16384, priority => 0 },
	{ name => 'touch',    label => 'Touch',          start => 10, end => 19, base_weight => 4096,  priority => 1 },
	{ name => 'visible',  label => 'Visible',        start => 20, end => 29, base_weight => 2048,  priority => 2 },
	{ name => 'house',    label => 'House',          start => 30, end => 39, base_weight => 1024,  priority => 3 },
	{ name => 'agents',   label => 'Agents',         start => 40, end => 49, base_weight => 256,   priority => 4 },
	{ name => 'batch',    label => 'Batch',          start => 50, end => 59, base_weight => 64,    priority => 5 },
	{ name => 'idle',     label => 'Idle',           start => 60, end => 69, base_weight => 16,    priority => 6 },
	{ name => 'deferred', label => 'Deferred',       start => 70, end => 79, base_weight => 4,     priority => 7 },
	{ name => 'reserved', label => 'Reserved',       start => 80, end => 99, base_weight => 1,     priority => 8 },
);
our %JPN_CLASS_BASE = (
	rt => 5, touch => 15, visible => 25, house => 35, agents => 45,
	batch => 55, idle => 65, deferred => 75,
);

sub jpn_policy {
	return {
		min => 0, max => 99,
		bands => [ map { { %$_ } } @JPN_BANDS ],
		class_base => { %JPN_CLASS_BASE },
		touch_lease_ms => $JPN_TOUCH_LEASE_MS,
		decay_ms => $JPN_DECAY_MS,
	};
}

sub jpn_valid {
	my ($jpn) = @_;
	return 0 unless defined $jpn && !ref $jpn && $jpn =~ /^\d+$/;
	return $jpn >= 0 && $jpn <= 99 ? 1 : 0;
}

sub jpn_band {
	my ($jpn) = @_;
	return undef unless &jpn_valid($jpn);
	foreach my $band ( @JPN_BANDS ) {
		return { %$band } if $jpn >= $band->{'start'} && $jpn <= $band->{'end'};
	}
	return undef;
}

sub jpn_band_name { my $band = &jpn_band($_[0]); return $band ? $band->{'name'} : undef }

sub jpn_band_label { my $band = &jpn_band($_[0]); return $band ? $band->{'label'} : undef }

sub jpn_class_base {
	my ($class) = @_;
	return undef unless defined $class && !ref $class && length $class;
	return $JPN_CLASS_BASE{lc $class};
}

sub jpn_band_weight {
	my ($jpn) = @_;
	my $band = &jpn_band($jpn);
	return undef unless $band;
	# Same formula as weight() in kernel/crates/j-core/src/priority.rs:
	# base(band) * (10 - grade) / 10, at least 1.
	my $grade = $jpn % 10;
	my $weight = int($band->{'base_weight'} * (10 - $grade) / 10);
	return $weight < 1 ? 1 : $weight;
}

sub jpn_nice {
	my ($jpn) = @_;
	return undef unless &jpn_valid($jpn);
	return -20 + int($jpn * 39 / 99);
}

sub jpn_cgroup_weight {
	my ($jpn) = @_;
	my $weight = &jpn_band_weight($jpn);
	return undef unless defined $weight;
	return 1 if $weight < 1;
	return 10000 if $weight > 10000;
	return $weight + 0;
}

sub jpn_touch_raise {
	my ($base_jpn) = @_;
	return undef unless &jpn_valid($base_jpn);
	return $base_jpn + 0 if $base_jpn < 10;
	my $raised = 10 + int($base_jpn * 10 / 100);
	return $raised > 19 ? 19 : $raised;
}

sub jpn_touch_lease_state {
	my ($base_jpn, $now_ms, $lease_until_ms, $opt) = @_;
	return undef unless &jpn_valid($base_jpn);
	$opt = {} unless ref $opt eq 'HASH';
	my $decay_ms = defined $opt->{'decay_ms'} ? $opt->{'decay_ms'} + 0 : $JPN_DECAY_MS;
	my $raised = &jpn_touch_raise($base_jpn);
	my $state = 'base';
	my $jpn = $base_jpn + 0;
	my $remaining = 0;
	if (defined $lease_until_ms && !ref $lease_until_ms && $lease_until_ms > 0) {
		my $now = defined $now_ms ? $now_ms + 0 : 0;
		my $gap = $base_jpn - $raised;
		if ($now <= $lease_until_ms) {
			$state = 'leased';
			$remaining = $lease_until_ms - $now;
			$jpn = $raised;
		}
		elsif ($gap > 0) {
			my $elapsed = $now - $lease_until_ms;
			if ($elapsed < $decay_ms) {
				$state = 'decaying';
				my $moved = int($gap * $elapsed / ($decay_ms > 0 ? $decay_ms : 1));
				$jpn = $raised + $moved;
				$jpn = $base_jpn if $jpn >= $base_jpn;
			}
		}
	}
	my $band = &jpn_band($jpn);
	return {
		base_jpn => $base_jpn + 0,
		jpn => $jpn + 0,
		raised_jpn => $raised + 0,
		band => $band->{'name'},
		band_label => $band->{'label'},
		state => $state,
		remaining_ms => $remaining + 0,
		weight => &jpn_band_weight($jpn),
		nice => &jpn_nice($jpn),
		cgroup_weight => &jpn_cgroup_weight($jpn),
	};
}

1;
