#!/usr/bin/perl
# Real sensors on a Linux computer, the desktop counterpart to the phone's
# sensor bridge. It reads the standard kernel surfaces (power_supply, thermal,
# hwmon, backlight, IIO, proc) and prints one JSON snapshot or a short human
# report. A host that is not this computer is read over ssh by sending this same
# script and asking it for JSON, so a laptop or table needs no checkout:
#
#   perl scripts/sensors_linux.pl                     # this computer, human
#   perl scripts/sensors_linux.pl --json              # this computer, machine
#   perl scripts/sensors_linux.pl --host table        # table over ssh, human
#   perl scripts/sensors_linux.pl --host table --json # table over ssh, machine
#   perl scripts/sensors_linux.pl --host table,laptop --json
#   perl scripts/sensors_linux.pl --root DIR --json   # tests: DIR/sys, DIR/proc
#   perl scripts/sensors_linux.pl --selftest
#
# It never writes a reading to a file, never starts a daemon and never needs a
# non-core Perl module. A missing sensor is reported as an ok=0 reading plus its
# key in `missing`; a missing ssh host is one failed host, not a crash.
use strict;
use warnings;
use utf8;

use Getopt::Long qw(GetOptions);
use JSON::PP ();
use File::Spec ();
use Symbol qw(gensym);
use IO::Select;
use IPC::Open3 ();

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my ($opt_json, $opt_selftest, $opt_help, $opt_list, $opt_no_tools);
my (@opt_hosts, $opt_timeout, $opt_root, $opt_ssh_command);
GetOptions(
	'json'          => \$opt_json,
	'selftest'      => \$opt_selftest,
	'list'          => \$opt_list,
	'no-tools'      => \$opt_no_tools,
	'host=s'        => \@opt_hosts,
	'timeout=i'     => \$opt_timeout,
	'root=s'        => \$opt_root,
	'ssh-command=s' => \$opt_ssh_command,
	'help|h'        => \$opt_help,
) or do {
	print STDERR "usage: perl scripts/sensors_linux.pl [--json] [--host HOST[,HOST...]] [--root DIR] [--selftest]\n";
	exit 2;
};
if ($opt_help) {
	print <<'USAGE';
usage: perl scripts/sensors_linux.pl [options]

  --json              print one JSON snapshot (or {ok,hosts:[...]} for many)
  --host HOST[,HOST]  read each host over ssh instead of this computer; repeatable
  --timeout SECONDS   each ssh round trip's timeout (default 15)
  --root DIR          read DIR/sys, DIR/proc and DIR/etc (tests and fixtures)
  --no-tools          do not run iw/ip; read kernel files only
  --list              list the reading keys this host produced
  --selftest          run the built-in collector checks
  --help              this text
USAGE
	exit 0;
}

$opt_timeout = 15 unless defined $opt_timeout && $opt_timeout > 0;
$opt_timeout = 2 if $opt_timeout < 2;
$opt_timeout = 60 if $opt_timeout > 60;
$opt_ssh_command = 'ssh' unless defined $opt_ssh_command && length $opt_ssh_command;

my $DEFAULT_MAX_CHARS = 200;

sub trim {
	my ($s) = @_;
	return '' unless defined $s && !ref $s;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub json_encoder {
	return JSON::PP->new->utf8->canonical->allow_nonref;
}

sub say_json {
	my ($value) = @_;
	print json_encoder()->encode($value), "\n";
}

sub read_text {
	my ($path) = @_;
	return '' unless defined $path && length $path && -f $path;
	open my $fh, '<', $path or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub read_trim {
	my ($path) = @_;
	return trim(read_text($path));
}

sub read_number {
	my ($path) = @_;
	my $text = read_trim($path);
	return undef unless length $text && $text =~ /^-?\d+(?:\.\d+)?$/;
	return $text + 0;
}

sub read_int {
	my ($path) = @_;
	my $n = read_number($path);
	return undef unless defined $n;
	return int($n);
}

sub dir_entries {
	my ($path) = @_;
	return () unless defined $path && length $path && -d $path;
	opendir(my $dh, $path) or return ();
	my @names = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
	closedir $dh;
	return sort @names;
}

sub sys_path {
	my ($rel) = @_;
	return defined $opt_root && length $opt_root
		? File::Spec->catfile($opt_root, 'sys', $rel)
		: File::Spec->catfile('/', 'sys', $rel);
}

sub proc_path {
	my ($rel) = @_;
	return defined $opt_root && length $opt_root
		? File::Spec->catfile($opt_root, 'proc', $rel)
		: File::Spec->catfile('/', 'proc', $rel);
}

sub etc_path {
	my ($rel) = @_;
	return defined $opt_root && length $opt_root
		? File::Spec->catfile($opt_root, 'etc', $rel)
		: File::Spec->catfile('/', 'etc', $rel);
}

sub round_to {
	my ($value, $places) = @_;
	return undef unless defined $value;
	my $scale = 10 ** ($places // 2);
	return int($value * $scale + ($value < 0 ? -0.5 : 0.5)) / $scale;
}

sub captured_at_ms {
	require Time::HiRes;
	return int(Time::HiRes::time() * 1000);
}

sub hostname {
	my $text = read_trim(proc_path('sys/kernel/hostname'));
	$text = read_trim(etc_path('hostname')) unless length $text;
	if (!length $text) {
		eval { require Sys::Hostname; $text = Sys::Hostname::hostname() };
	}
	return $text;
}

# --- power -------------------------------------------------------------------

sub collect_power {
	my @batteries;
	my $ac_online;
	my @supplies = dir_entries(sys_path('class/power_supply'));
	foreach my $name ( @supplies ) {
		my $base = sys_path("class/power_supply/$name");
		my $type = lc(read_trim("$base/type"));
		my $online = read_int("$base/online");
		if ($type eq 'mains' || $type eq 'usb' || $type eq 'usb-c'
			|| $name =~ /^(?:ac|adp|acad|usb)/i) {
			$ac_online = 1 if defined $online && $online > 0;
			next;
		}
		next unless $type eq 'battery' || $name =~ /^bat/i;
		my %battery = (
			name   => $name,
			type   => $type || 'battery',
			status => read_trim("$base/status"),
		);
		my $percent = read_int("$base/capacity");
		$battery{'percent'} = $percent if defined $percent;
		foreach my $field ( qw(cycle_count voltage_now voltage_min_design
			energy_now energy_full energy_full_design charge_now charge_full) ) {
			my $value = read_int("$base/$field");
			$battery{$field} = $value if defined $value;
		}
		my $power_now = read_int("$base/power_now");
		$power_now = read_int("$base/current_now") unless defined $power_now;
		$battery{'power_now'} = $power_now if defined $power_now;
		my $minutes;
		my $hint = read_int("$base/time_to_empty_now");
		if (defined $hint && $hint > 0) {
			$minutes = int($hint / 60);
		}
		elsif (defined $power_now && $power_now > 0) {
			my $energy = defined $battery{'energy_now'} ? $battery{'energy_now'}
				: defined $battery{'charge_now'} ? $battery{'charge_now'} : undef;
			$minutes = int($energy / $power_now * 60) if defined $energy && $energy > 0;
		}
		$battery{'time_to_empty_min'} = $minutes if defined $minutes;
		push @batteries, \%battery;
	}
	if (!scalar @batteries) {
		return { ok => 0, error => 'no battery', plugged => (defined $ac_online ? ($ac_online ? 1 : 0) : undef) };
	}
	my $first = $batteries[0];
	my %out = (
		ok        => 1,
		batteries => \@batteries,
		percent   => $first->{'percent'},
		status    => $first->{'status'} || '',
		plugged   => (defined $ac_online ? ($ac_online ? 1 : 0)
			: (($first->{'status'} || '') =~ /charg|full/i ? 1 : 0)),
	);
	$out{'time_to_empty_min'} = $first->{'time_to_empty_min'}
		if defined $first->{'time_to_empty_min'};
	return \%out;
}

# --- thermal and fans --------------------------------------------------------

sub collect_thermal {
	my (@sensors, @fans);
	foreach my $zone ( dir_entries(sys_path('class/thermal')) ) {
		next unless $zone =~ /^thermal_zone\d+$/;
		my $base = sys_path("class/thermal/$zone");
		my $milli = read_int("$base/temp");
		next unless defined $milli;
		push @sensors, {
			name   => read_trim("$base/type") || $zone,
			c      => round_to($milli / 1000, 1),
			source => $zone,
		};
	}
	foreach my $hwmon ( dir_entries(sys_path('class/hwmon')) ) {
		next unless $hwmon =~ /^hwmon\d+$/;
		my $base = sys_path("class/hwmon/$hwmon");
		my $chip = read_trim("$base/name") || $hwmon;
		foreach my $file ( dir_entries($base) ) {
			if ($file =~ /^(temp\d+)_input$/) {
				my $milli = read_int("$base/$file");
				next unless defined $milli;
				my $label = read_trim("$base/${1}_label") || "${chip} ${1}";
				push @sensors, {
					name   => $label,
					c      => round_to($milli / 1000, 1),
					source => "$hwmon/$file",
				};
			}
			elsif ($file =~ /^(fan\d+)_input$/) {
				my $rpm = read_int("$base/$file");
				next unless defined $rpm;
				my $label = read_trim("$base/${1}_label") || "${chip} ${1}";
				push @fans, { name => $label, rpm => $rpm };
			}
		}
	}
	return { ok => 0, error => 'no thermal sensor' } unless scalar @sensors;
	my ($max) = sort { $b <=> $a } map { $_->{'c'} } @sensors;
	return {
		ok      => 1,
		max_c   => $max,
		sensors => \@sensors,
		fans    => \@fans,
	};
}

# --- display, memory, load ---------------------------------------------------

sub collect_backlight {
	my @panels;
	foreach my $name ( dir_entries(sys_path('class/backlight')) ) {
		my $base = sys_path("class/backlight/$name");
		my $current = read_int("$base/actual_brightness");
		$current = read_int("$base/brightness") unless defined $current;
		my $max = read_int("$base/max_brightness");
		next unless defined $current && defined $max && $max > 0;
		push @panels, {
			name    => $name,
			percent => round_to($current / $max * 100, 0),
			current => $current,
			max     => $max,
		};
	}
	return { ok => 0, error => 'no backlight' } unless scalar @panels;
	return { ok => 1, panels => \@panels, percent => $panels[0]->{'percent'} };
}

sub collect_memory {
	my %field;
	foreach my $line ( split /\r?\n/, read_text(proc_path('meminfo')) ) {
		next unless $line =~ /^(MemTotal|MemFree|MemAvailable|Buffers|Cached):\s+(\d+)/;
		$field{$1} = $2 + 0;
	}
	return { ok => 0, error => 'no meminfo' } unless $field{'MemTotal'};
	my $total = $field{'MemTotal'};
	my $available = $field{'MemAvailable'};
	$available = $field{'MemFree'} if !defined $available;
	my $used = $total - $available;
	return {
		ok            => 1,
		total_mb      => int($total / 1024),
		available_mb  => int($available / 1024),
		used_mb       => int($used / 1024),
		used_percent  => $total > 0 ? round_to($used / $total * 100, 0) : undef,
	};
}

sub collect_load {
	my $line = read_text(proc_path('loadavg'));
	return { ok => 0, error => 'no loadavg' } unless $line =~ /^(\S+)\s+(\S+)\s+(\S+)/;
	return { ok => 1, one => $1 + 0, five => $2 + 0, fifteen => $3 + 0 };
}

sub collect_uptime {
	my $line = read_text(proc_path('uptime'));
	return { ok => 0, error => 'no uptime' } unless $line =~ /^(\d+(?:\.\d+)?)/;
	return { ok => 1, seconds => int($1 + 0) };
}

# --- network -----------------------------------------------------------------

sub run_tool {
	my (@argv) = @_;
	return '' if $opt_no_tools;
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, gensym(), @argv) };
	return '' unless $pid;
	close $in;
	my $text = do { local $/; <$out> // '' };
	close $out;
	waitpid($pid, 0);
	return $text;
}

sub collect_network {
	my @interfaces;
	my %wireless;
	foreach my $line ( split /\r?\n/, read_text(proc_path('net/wireless')) ) {
		next unless $line =~ /^\s*([^:\s]+):\s*(\S+)\s+(\S+)\s+(\S+)/;
		my $name = $1;
		$wireless{$name} = {
			quality => ($2 + 0),
			rssi_dbm => ($4 + 0),
		};
	}
	foreach my $name ( dir_entries(sys_path('class/net')) ) {
		next if $name eq 'lo';
		my $base = sys_path("class/net/$name");
		my %iface = (
			name      => $name,
			state     => read_trim("$base/operstate"),
			mac       => read_trim("$base/address"),
			wireless  => exists $wireless{$name} ? 1 : 0,
		);
		my $speed = read_int("$base/speed");
		$iface{'link_speed_mbps'} = $speed if defined $speed && $speed > 0;
		if ($iface{'wireless'}) {
			$iface{'rssi_dbm'} = $wireless{$name}->{'rssi_dbm'};
			$iface{'link_quality'} = $wireless{$name}->{'quality'};
			my $link = run_tool('iw', 'dev', $name, 'link');
			if (length $link) {
				$iface{'ssid'} = $1 if $link =~ /^\s*SSID:\s*(.+)$/m;
				$iface{'frequency_mhz'} = int($1) if $link =~ /^\s*freq:\s*(\d+(?:\.\d+)?)/m;
				$iface{'rssi_dbm'} = int($1) if $link =~ /^\s*signal:\s*(-?\d+)/m;
				$iface{'link_speed_mbps'} = int($1) if $link =~ /^\s*tx bitrate:\s*(\d+(?:\.\d+)?)/m;
			}
			my $addr = run_tool('ip', '-o', '-4', 'addr', 'show', $name);
			$iface{'ip'} = $1 if $addr =~ /\binet\s+([0-9.]+)(?:\/\d+)?/;
		}
		push @interfaces, \%iface;
	}
	my ($wifi) = grep { $_->{'wireless'} } @interfaces;
	if ($wifi) {
		return {
			ok             => 1,
			available      => (($wifi->{'state'} || '') eq 'up' ? 1 : 0),
			interface      => $wifi->{'name'},
			ssid           => $wifi->{'ssid'} || '',
			rssi_dbm       => $wifi->{'rssi_dbm'},
			link_speed_mbps => $wifi->{'link_speed_mbps'},
			frequency_mhz  => $wifi->{'frequency_mhz'},
			ip             => $wifi->{'ip'} || '',
			interfaces     => \@interfaces,
		};
	}
	return { ok => 1, available => 0, interfaces => \@interfaces };
}

# --- IIO hardware sensors ----------------------------------------------------

sub iio_unit {
	my ($channel) = @_;
	return 'm/s^2' if $channel =~ /^accel/;
	return 'rad/s' if $channel =~ /^anglvel/;
	return 'gauss' if $channel =~ /^magn/;
	return 'lx' if $channel =~ /^illuminance/;
	return 'kPa' if $channel =~ /^pressure/;
	return 'C' if $channel =~ /^temp/;
	return '%' if $channel =~ /^humidity/;
	return '';
}

sub collect_iio {
	my @devices;
	my %aggregate;
	foreach my $device ( dir_entries(sys_path('bus/iio/devices')) ) {
		next unless $device =~ /^iio:device\d+$/;
		my $base = sys_path("bus/iio/devices/$device");
		my $name = read_trim("$base/name") || $device;
		my @channels;
		foreach my $file ( dir_entries($base) ) {
			next unless $file =~ /^in_(.+)_(raw|input)$/;
			my $channel = $1;
			my $kind = $2;
			my $raw = read_number("$base/$file");
			next unless defined $raw;
			my $value = $raw;
			if ($kind eq 'raw') {
				my $scale = read_number("$base/in_${channel}_scale");
				$scale = read_number("$base/in_" . ($channel =~ /^([a-z]+)_/ ? $1 : $channel) . "_scale")
					unless defined $scale;
				$scale = read_number("$base/scale") unless defined $scale;
				my $offset = read_number("$base/in_${channel}_offset");
				$offset = 0 unless defined $offset;
				$value = ($raw + $offset) * ($scale // 1);
			}
			my %entry = (
				channel => $channel,
				value   => round_to($value, 4),
				unit    => iio_unit($channel),
			);
			$entry{'raw'} = $raw if $kind eq 'raw';
			push @channels, \%entry;
		}
		next unless scalar @channels;
		push @devices, { name => $name, device => $device, channels => \@channels };
		foreach my $axis ( qw(x y z) ) {
			my ($accel) = grep { $_->{'channel'} eq "accel_$axis" } @channels;
			$aggregate{'accelerometer'}->{$axis} = $accel->{'value'} if $accel;
			my ($gyro) = grep { $_->{'channel'} eq "anglvel_$axis" } @channels;
			$aggregate{'gyroscope'}->{$axis} = $gyro->{'value'} if $gyro;
			my ($magn) = grep { $_->{'channel'} eq "magn_$axis" } @channels;
			$aggregate{'magnetic_field'}->{$axis} = $magn->{'value'} if $magn;
		}
		foreach my $channel ( @channels ) {
			if ($channel->{'channel'} =~ /^illuminance/) {
				$aggregate{'light'} = { value => $channel->{'value'}, unit => 'lx' };
			}
			elsif ($channel->{'channel'} =~ /^proximity/) {
				$aggregate{'proximity'} = { value => $channel->{'value'}, unit => '' };
			}
			elsif ($channel->{'channel'} =~ /^pressure/) {
				$aggregate{'pressure'} = { value => $channel->{'value'}, unit => 'kPa' };
			}
			elsif ($channel->{'channel'} =~ /^temp/) {
				$aggregate{'temperature'} = { value => $channel->{'value'}, unit => 'C' };
			}
		}
	}
	return { ok => 0, error => 'no IIO sensor' } unless scalar @devices;
	my %out = (ok => 1, devices => \@devices);
	foreach my $key ( keys %aggregate ) {
		my $entry = $aggregate{$key};
		my %reading = (ok => 1, name => $key);
		if (ref $entry eq 'HASH' && (exists $entry->{'x'} || exists $entry->{'y'} || exists $entry->{'z'})) {
			$reading{'values'} = [ map { defined $entry->{$_} ? $entry->{$_} : 0 } qw(x y z) ];
			$reading{'unit'} = $key eq 'accelerometer' ? 'm/s^2'
				: $key eq 'gyroscope' ? 'rad/s' : 'gauss';
		}
		else {
			$reading{'value'} = $entry->{'value'};
			$reading{'unit'} = $entry->{'unit'} || '';
		}
		$out{$key} = \%reading;
	}
	return \%out;
}

# --- snapshot and report -----------------------------------------------------

sub collect_snapshot {
	my %readings = (
		battery    => collect_power(),
		thermal    => collect_thermal(),
		backlight  => collect_backlight(),
		memory     => collect_memory(),
		load       => collect_load(),
		uptime     => collect_uptime(),
		wifi       => collect_network(),
		iio        => collect_iio(),
	);
	my @missing = grep { !$readings{$_}->{'ok'} } sort keys %readings;
	return {
		ok          => 1,
		host        => 'local',
		hostname    => hostname(),
		source      => 'linux',
		captured_at => captured_at_ms(),
		readings    => \%readings,
		missing     => \@missing,
	};
}

sub host_label {
	my ($snapshot) = @_;
	return $snapshot->{'host'} eq 'local'
		? 'this computer' : $snapshot->{'host'};
}

sub print_snapshot {
	my ($snapshot) = @_;
	my $r = $snapshot->{'readings'} || {};
	print 'host: ', host_label($snapshot);
	my $hname = $snapshot->{'hostname'};
	print ' (', $hname, ')' if defined $hname && length $hname;
	print "\n";
	if ($r->{'battery'}->{'ok'}) {
		my $b = $r->{'battery'};
		printf "Battery: %s%% %s%s", defined $b->{'percent'} ? $b->{'percent'} : '?',
			$b->{'status'} || '', $b->{'plugged'} ? ' (AC connected)' : '';
		printf ", %d min left", $b->{'time_to_empty_min'} if defined $b->{'time_to_empty_min'};
		print "\n";
	}
	if ($r->{'thermal'}->{'ok'}) {
		printf "Thermal: %.1f C max\n", $r->{'thermal'}->{'max_c'};
		foreach my $sensor ( @{ $r->{'thermal'}->{'sensors'} } ) {
			printf "  %-28s %.1f C\n", $sensor->{'name'}, $sensor->{'c'};
		}
		foreach my $fan ( @{ $r->{'thermal'}->{'fans'} || [] } ) {
			printf "  fan %-24s %d rpm\n", $fan->{'name'}, $fan->{'rpm'};
		}
	}
	printf "Backlight: %s%%\n", $r->{'backlight'}->{'percent'} if $r->{'backlight'}->{'ok'};
	if ($r->{'memory'}->{'ok'}) {
		printf "Memory: %d/%d MB (%s%% used)\n", $r->{'memory'}->{'used_mb'},
			$r->{'memory'}->{'total_mb'},
			defined $r->{'memory'}->{'used_percent'} ? $r->{'memory'}->{'used_percent'} : '?';
	}
	printf "Load: %.2f %.2f %.2f\n", $r->{'load'}->{'one'}, $r->{'load'}->{'five'}, $r->{'load'}->{'fifteen'}
		if $r->{'load'}->{'ok'};
	if ($r->{'uptime'}->{'ok'}) {
		my $days = int($r->{'uptime'}->{'seconds'} / 86400);
		my $hours = int(($r->{'uptime'}->{'seconds'} % 86400) / 3600);
		printf "Uptime: %dd %dh\n", $days, $hours;
	}
	if ($r->{'wifi'}->{'ok'}) {
		my $w = $r->{'wifi'};
		if ($w->{'available'}) {
			printf "Wi-Fi: %s %s", $w->{'interface'} || '', $w->{'ssid'} || '(hidden)';
			printf " %d dBm", $w->{'rssi_dbm'} if defined $w->{'rssi_dbm'};
			printf " %d Mbps", $w->{'link_speed_mbps'} if defined $w->{'link_speed_mbps'};
			printf " %d MHz", $w->{'frequency_mhz'} if defined $w->{'frequency_mhz'};
			printf " %s", $w->{'ip'} if length $w->{'ip'} || 0;
			print "\n";
		}
		else {
			print "Wi-Fi: not connected\n";
		}
	}
	foreach my $key ( qw(accelerometer gyroscope light proximity pressure temperature magnetic_field) ) {
		next unless $r->{'iio'}->{'ok'} && $r->{'iio'}->{$key};
		my $sensor = $r->{'iio'}->{$key};
		if (ref $sensor->{'values'} eq 'ARRAY') {
			printf "%s: %s %s\n", ucfirst($key),
				join(', ', map { sprintf('%.3f', $_) } @{ $sensor->{'values'} }),
				$sensor->{'unit'} || '';
		}
		else {
			printf "%s: %s %s\n", ucfirst($key), $sensor->{'value'}, $sensor->{'unit'} || '';
		}
	}
	if (scalar @{ $snapshot->{'missing'} || [] }) {
		print 'missing: ', join(', ', @{ $snapshot->{'missing'} }), "\n";
	}
}

# --- ssh ---------------------------------------------------------------------

sub shell_quote {
	my ($text) = @_;
	return "''" unless defined $text && length $text;
	$text =~ s/'/'"'"'/g;
	return "'$text'";
}

sub run_capture {
	my ($seconds, @argv) = @_;
	my $err = gensym();
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @argv) };
	return { ok => 0, error => 'could not run ' . ($argv[0] // 'ssh') . ': ' . ($@ || 'open failed') }
		unless $pid;
	close $in;
	my $select = IO::Select->new($out, $err);
	my ($stdout, $stderr) = ('', '');
	my $deadline = time + $seconds;
	while ($select->count) {
		my $left = $deadline - time;
		last if $left <= 0;
		my @ready = $select->can_read($left > 0.2 ? 0.2 : $left);
		foreach my $fh ( @ready ) {
			my $chunk;
			my $n = sysread($fh, $chunk, 65536);
			if (!defined $n || !$n) { $select->remove($fh); next; }
			if ($fh == $out) {
				$stdout .= $chunk;
				$stdout = substr($stdout, 0, 524288) if length($stdout) > 524288;
			}
			else {
				$stderr .= $chunk;
				$stderr = substr($stderr, 0, 4096) if length($stderr) > 4096;
			}
		}
	}
	my $timed_out = $select->count ? 1 : 0;
	kill 'TERM', $pid if $timed_out;
	close $out;
	close $err;
	waitpid($pid, 0);
	my $status = $? == -1 ? 127 : ($? & 127 ? 128 + ($? & 127) : ($? >> 8));
	return { ok => 1, stdout => $stdout, stderr => $stderr, status => $status, timed_out => $timed_out };
}

sub remote_command {
	my ($source) = @_;
	require MIME::Base64;
	my $b64 = MIME::Base64::encode_base64($source, '');
	return "perl -MMIME::Base64 -e 'eval decode_base64(shift)' " . shell_quote($b64) . ' --json';
}

sub read_self {
	my $path = $0;
	return '' unless defined $path && length $path && -f $path;
	return read_text($path);
}

sub run_remote {
	my ($host, $source) = @_;
	my @argv = (
		$opt_ssh_command,
		'-o', 'BatchMode=yes',
		'-o', 'ConnectTimeout=' . $opt_timeout,
		'-o', 'StrictHostKeyChecking=accept-new',
		'-o', 'LogLevel=ERROR',
		$host,
		remote_command($source),
	);
	my $cap = run_capture($opt_timeout + 5, @argv);
	return { ok => 0, host => $host, error => $cap->{'error'} || 'ssh did not answer' }
		unless $cap->{'ok'};
	return { ok => 0, host => $host, error => 'the host did not answer in time' }
		if $cap->{'timed_out'};
	if ($cap->{'status'} != 0) {
		my $said = trim($cap->{'stderr'});
		$said = 'ssh exited ' . $cap->{'status'} unless length $said;
		return { ok => 0, host => $host, error => $said };
	}
	my $data = eval { JSON::PP::decode_json($cap->{'stdout'} // '') };
	return { ok => 0, host => $host, error => 'the host returned invalid JSON' }
		unless ref $data eq 'HASH';
	$data->{'host'} = $host;
	return $data;
}

# --- targets -----------------------------------------------------------------

sub targets {
	my @raw;
	foreach my $value ( @opt_hosts ) {
		next unless defined $value;
		push @raw, split /,/, $value;
	}
	@raw = ('local') unless scalar @raw;
	my @out;
	my %seen;
	foreach my $name ( @raw ) {
		$name = trim($name);
		next unless length $name;
		next if $seen{$name}++;
		my $local = lc $name;
		if ($local eq 'local' || $local eq 'self' || $local eq 'this'
			|| $local eq 'this-computer' || $name eq hostname()) {
			push @out, 'local';
			next;
		}
		next unless $name =~ /^[A-Za-z0-9._-]{1,255}$/;
		push @out, $name;
	}
	return @out;
}

# --- selftest ----------------------------------------------------------------

sub run_selftest {
	require File::Temp;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my $old_root = $opt_root;
	$opt_root = $dir;
	my $write = sub {
		my ($rel, $value) = @_;
		my $path = File::Spec->catfile($dir, $rel);
		my ($volume, $dirs, $file) = File::Spec->splitpath($path);
		my $parent = File::Spec->catpath($volume, $dirs, '');
		if ($parent && !-d $parent) {
			require File::Path;
			File::Path::make_path($parent);
		}
		open my $fh, '>', $path or return;
		print {$fh} $value;
		close $fh;
	};
	$write->('sys/class/power_supply/BAT0/type', "Battery\n");
	$write->('sys/class/power_supply/BAT0/capacity', "82\n");
	$write->('sys/class/power_supply/BAT0/status', "Discharging\n");
	$write->('sys/class/power_supply/AC/type', "Mains\n");
	$write->('sys/class/power_supply/AC/online', "0\n");
	$write->('sys/class/thermal/thermal_zone0/type', "x86_pkg_temp\n");
	$write->('sys/class/thermal/thermal_zone0/temp', "54000\n");
	$write->('proc/meminfo', "MemTotal: 16384000 kB\nMemAvailable: 8192000 kB\n");
	$write->('proc/loadavg', "0.42 0.51 0.60 2/100 1234\n");
	$write->('proc/uptime', "3700.00 1000.00\n");
	$write->('proc/sys/kernel/hostname', "selftest\n");
	my $ok = 1;
	my @failed;
	my $power = collect_power();
	push @failed, 'battery percent' unless $power->{'ok'} && $power->{'percent'} == 82;
	my $thermal = collect_thermal();
	push @failed, 'thermal max' unless $thermal->{'ok'} && $thermal->{'max_c'} == 54;
	my $memory = collect_memory();
	push @failed, 'memory percent' unless $memory->{'ok'} && $memory->{'used_percent'} == 50;
	$opt_root = $old_root;
	$ok = 0 if scalar @failed;
	say_json({
		ok       => $ok,
		selftest => 1,
		checks   => 4,
		failed   => \@failed,
	});
	return $ok ? 0 : 1;
}

# --- main --------------------------------------------------------------------

if ($opt_selftest) {
	exit(run_selftest());
}

my @targets = targets();
if (!scalar @targets) {
	if ($opt_json) {
		say_json({ ok => 0, error => 'no valid host' });
	}
	else {
		print STDERR "no valid host\n";
	}
	exit 2;
}
my @results;
my $failed = 0;
foreach my $target ( @targets ) {
	my $snapshot;
	if ($target eq 'local') {
		$snapshot = collect_snapshot();
	}
	else {
		$snapshot = run_remote($target, read_self());
	}
	push @results, $snapshot;
	$failed++ unless $snapshot->{'ok'};
}

if ($opt_list) {
	my @keys;
	my %seen;
	foreach my $snapshot ( @results ) {
		next unless $snapshot->{'ok'};
		foreach my $key ( sort keys %{ $snapshot->{'readings'} || {} } ) {
			next unless $snapshot->{'readings'}->{$key}->{'ok'};
			next if $seen{$key}++;
			push @keys, $key;
		}
	}
	if ($opt_json) {
		say_json({ ok => ($failed < scalar @results) ? 1 : 0, readings => \@keys });
	}
	else {
		print join("\n", @keys), "\n" if scalar @keys;
	}
	exit(($failed < scalar @results) ? 0 : 1);
}

if ($opt_json) {
	if (scalar @results == 1) {
		say_json($results[0]);
	}
	else {
		say_json({ ok => ($failed < scalar @results) ? 1 : 0, hosts => \@results });
	}
}
else {
	foreach my $i ( 0 .. $#results ) {
		my $snapshot = $results[$i];
		if (!$snapshot->{'ok'}) {
			printf "host %s: %s\n", $snapshot->{'host'} || '?', $snapshot->{'error'} || 'no answer';
			next;
		}
		print_snapshot($snapshot);
		print "\n" if $i < $#results;
	}
}

exit(($failed < scalar @results) ? 0 : 1);
