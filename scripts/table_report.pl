#!/usr/bin/env perl
# table_report.pl - report the table computer's condition to the house through
# the Pico 2 W's USB serial relay (the table side of jkeyboard slice 4).
#
#   perl scripts/table_report.pl                    # heartbeat loop (20 s)
#   perl scripts/table_report.pl --once             # send one report and exit
#   perl scripts/table_report.pl --status           # print one report JSON, no serial
#   perl scripts/table_report.pl --dry-run          # print the report JSON, no serial
#   perl scripts/table_report.pl --marker "reason"  # leave a boot marker for the next report
#   perl scripts/table_report.pl --port /dev/ttyACM0
#
# Reports are `JAWNREPORT {json}` lines on the Pico CDC port. The Pico forwards
# them as host_report frames over the house socket; commands from the house
# arrive as `JAWNCMD {json}` lines (report_now/collect only — this script treats
# them as data and never executes a shell command from them). Only named,
# bounded diagnostic fields are sent; no password, key, environment or raw log
# leaves the table.
use strict;
use warnings;
use utf8;

use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use JSON::PP ();
use POSIX ();
use Time::HiRes qw(sleep time);

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

my $JSON = JSON::PP->new->canonical;
my $MARKER_DIR  = "$ENV{'HOME'}/.local/state/jawnos";
my $MARKER_FILE = "$MARKER_DIR/table-report-marker";

my %opt = (
	port     => '',
	interval => 20,
	once     => 0,
	dry_run  => 0,
	status   => 0,
	marker   => '',
	help     => 0,
);
my @args = @ARGV;
while (@args) {
	my $a = shift @args;
	if ($a eq '--port') { $opt{'port'} = shift(@args) // ''; next; }
	if ($a =~ /^--port=(.*)$/) { $opt{'port'} = $1; next; }
	if ($a eq '--interval') { $opt{'interval'} = shift(@args) // 20; next; }
	if ($a =~ /^--interval=(.*)$/) { $opt{'interval'} = $1; next; }
	if ($a eq '--once') { $opt{'once'} = 1; next; }
	if ($a eq '--dry-run') { $opt{'dry_run'} = 1; next; }
	if ($a eq '--status') { $opt{'status'} = 1; next; }
	if ($a eq '--marker') { $opt{'marker'} = shift(@args) // ''; next; }
	if ($a =~ /^--marker=(.*)$/) { $opt{'marker'} = $1; next; }
	if ($a eq '--help' || $a eq '-h') { $opt{'help'} = 1; next; }
	die "table_report: unknown option $a (try --help)\n";
}
if ($opt{'help'}) {
	print <<'USAGE';
usage: perl scripts/table_report.pl [--port DEV] [--interval SEC] [--once]
                                    [--status|--dry-run] [--marker TEXT]

  --port DEV      serial port (default: the Pico 2 W by-id, else /dev/ttyACM0)
  --interval SEC  heartbeat seconds (default 20)
  --once          send one report and exit
  --status        print one report JSON without opening the port
  --dry-run       same as --status
  --marker TEXT   write a boot/diagnosis marker for the next report
USAGE
	exit 0;
}

$opt{'interval'} = 1 if $opt{'interval'} !~ /^\d+$/ || $opt{'interval'} < 1;

sub read_file_trim {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $s = <$fh> // '';
	close $fh;
	$s =~ s/^\s+|\s+$//g;
	return substr($s, 0, 200);
}

sub find_port {
	return $opt{'port'} if length $opt{'port'};
	my ($by_id) = glob('/dev/serial/by-id/usb-Raspberry_Pi_Pico_2W_*-if00');
	return $by_id if defined $by_id && length $by_id && -e $by_id;
	return '/dev/ttyACM0' if -e '/dev/ttyACM0';
	return '';
}

sub marker_take {
	return '' unless -f $MARKER_FILE;
	my $m = read_file_trim($MARKER_FILE);
	unlink $MARKER_FILE;
	return substr($m, 0, 120);
}

sub collect_report {
	my ($kind) = @_;
	my %r = (kind => ($kind || 'heartbeat'));
	$r{'at'} = int(time() * 1000);
	$r{'boot_id'} = read_file_trim('/proc/sys/kernel/random/boot_id');
	$r{'host'} = read_file_trim('/etc/hostname');
	my $up = read_file_trim('/proc/uptime');
	$r{'uptime_s'} = int($1) if $up =~ /^([0-9.]+)/;
	my $load = read_file_trim('/proc/loadavg');
	$r{'load1'} = 0 + $1 if $load =~ /^([0-9.]+)/;
	my %mem;
	if (open(my $mh, '<', '/proc/meminfo')) {
		while (<$mh>) {
			$mem{$1} = 0 + $2 if /^(\w+):\s+(\d+)/;
		}
		close $mh;
	}
	if ($mem{'MemTotal'}) {
		$r{'mem_total_mb'} = int($mem{'MemTotal'} / 1024);
		$r{'mem_avail_mb'} = int(($mem{'MemAvailable'} || $mem{'MemFree'} || 0) / 1024);
	}
	my @df = split /\n/, `df -Pk / 2>/dev/null`;
	if (@df >= 2) {
		my @c = split /\s+/, $df[1];
		if (@c >= 5 && $c[4] =~ /^(\d+)%$/) {
			$r{'root_use_pct'} = 0 + $1;
			$r{'root_free_mb'} = int($c[3] / 1024) if $c[3] =~ /^\d+$/;
		}
	}
	if (open(my $oh, '<', '/etc/os-release')) {
		while (<$oh>) {
			if (/^PRETTY_NAME="?([^"\n]+)"?/) { $r{'os'} = substr($1, 0, 80); last; }
		}
		close $oh;
	}
	my $rel = read_file_trim('/proc/sys/kernel/osrelease');
	$r{'kernel'} = substr($rel, 0, 80) if length $rel;
	my @failed = split /\n/, `timeout 2 systemctl --failed --no-legend --plain 2>/dev/null`;
	my @names;
	foreach my $line (@failed) {
		next unless $line =~ /^\s*(\S+\.service)\b/;
		push @names, substr($1, 0, 64);
		last if @names >= 8;
	}
	$r{'failed'} = \@names if @names;
	my $mk = marker_take();
	$r{'marker'} = $mk if length $mk;
	return \%r;
}

sub open_port {
	my ($port) = @_;
	system('stty', '-F', $port, '115200', 'raw', '-echo', '-crtscts') == 0
		or return undef;
	open(my $fh, '+<', $port) or return undef;
	binmode($fh, ':raw');
	my $flags = fcntl($fh, F_GETFL, 0);
	fcntl($fh, F_SETFL, $flags | O_NONBLOCK) if defined $flags;
	return $fh;
}

sub write_line {
	my ($fh, $line) = @_;
	my $data = $line . "\n";
	my $off = 0;
	while ($off < length($data)) {
		my $n = syswrite($fh, $data, length($data) - $off, $off);
		return 0 unless defined $n && $n > 0;
		$off += $n;
	}
	return 1;
}

sub send_report {
	my ($fh, $kind) = @_;
	my $report = collect_report($kind);
	my $line = 'JAWNREPORT ' . $JSON->encode($report);
	$line = substr($line, 0, 500);
	return write_line($fh, $line);
}

sub pump_commands {
	my ($fh, $buf) = @_;
	my $got = 0;
	while (1) {
		my $chunk = '';
		my $n = sysread($fh, $chunk, 4096);
		last unless defined $n && $n > 0;
		$buf .= $chunk;
		$got = 1;
	}
	while ($buf =~ s/^(.*?)\n//s) {
		my $line = $1;
		$line =~ s/\r$//;
		next unless $line =~ /^JAWNCMD\s+(\{.*\})\s*$/;
		my $cmd = eval { $JSON->decode($1) };
		next unless ref $cmd eq 'HASH';
		my $name = ($cmd->{'cmd'} || '') =~ s/[^A-Za-z0-9_-]//gr;
		if ($name eq 'report_now' || $name eq 'collect') {
			send_report($fh, 'request');
		}
	}
	$buf = substr($buf, -1024) if length($buf) > 4096;
	return ($buf, $got);
}

if (length $opt{'marker'}) {
	my $m = $opt{'marker'};
	$m =~ s/[\r\n\t]+/ /g;
	$m = substr($m, 0, 120);
	eval {
		require File::Path;
		File::Path::make_path($MARKER_DIR);
	};
	open(my $mf, '>', $MARKER_FILE) or die "table_report: cannot write marker: $!\n";
	print $mf $m;
	close $mf;
	print $JSON->encode({ ok => 1, marker => $m }), "\n";
	exit 0;
}

if ($opt{'dry_run'} || $opt{'status'}) {
	print $JSON->encode(collect_report($opt{'status'} ? 'status' : 'dry_run')), "\n";
	exit 0;
}

if ($opt{'once'}) {
	my $port = find_port();
	die "table_report: no Pico serial port found\n" unless length $port;
	my $fh = open_port($port) or die "table_report: cannot open $port\n";
	if (send_report($fh, 'boot')) {
		print $JSON->encode({ ok => 1, sent => 1, port => $port }), "\n";
		close $fh;
		exit 0;
	}
	close $fh;
	die "table_report: the report did not write\n";
}

my $fh;
my $buf = '';
my $next_beat = 0;
my $last_port = '';
while (1) {
	if (!$fh || !defined(fileno($fh))) {
		my $port = find_port();
		if (!length $port) {
			sleep 5;
			next;
		}
		$fh = open_port($port);
		if (!$fh) {
			sleep 5;
			next;
		}
		$last_port = $port;
		$buf = '';
		$next_beat = 0;
	}
	my $now = time();
	if ($now >= $next_beat) {
		if (!send_report($fh, 'heartbeat')) {
			close $fh;
			undef $fh;
			sleep 2;
			next;
		}
		$next_beat = $now + $opt{'interval'};
	}
	my $rin = '';
	vec($rin, fileno($fh), 1) = 1;
	my $wait = $next_beat - time();
	$wait = 0.2 if $wait < 0.2;
	$wait = 2 if $wait > 2;
	my $nfound = select(my $rout = $rin, undef, undef, $wait);
	if ($nfound && $nfound > 0) {
		($buf) = pump_commands($fh, $buf);
	}
}
