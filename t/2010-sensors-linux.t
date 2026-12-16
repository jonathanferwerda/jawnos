# tests-for: scripts/sensors_linux.pl
# covers:    the Linux sensor reader: power, thermal/hwmon, backlight, memory,
#            load, network, IIO aggregation, human and JSON output, host lists
#            over a fake ssh, and the selftest.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec ();
use JSON::PP ();
use JawnOSTest;

my $root = root();
my $script = "$root/scripts/sensors_linux.pl";
my $dir = tempdir(CLEANUP => 1);

sub write_file {
	my ($path, $value) = @_;
	my ($volume, $dirs, $file) = File::Spec->splitpath($path);
	my $parent = File::Spec->catpath($volume, $dirs, '');
	make_path($parent) if length $parent && !-d $parent;
	open my $fh, '>:encoding(UTF-8)', $path or die "write $path: $!";
	print {$fh} $value;
	close $fh;
	return $path;
}

my $fixture = "$dir/fixture";
write_file("$fixture/sys/class/power_supply/BAT0/type", "Battery\n");
write_file("$fixture/sys/class/power_supply/BAT0/capacity", "82\n");
write_file("$fixture/sys/class/power_supply/BAT0/status", "Discharging\n");
write_file("$fixture/sys/class/power_supply/BAT0/energy_now", "41000000\n");
write_file("$fixture/sys/class/power_supply/BAT0/power_now", "12300000\n");
write_file("$fixture/sys/class/power_supply/BAT0/time_to_empty_now", "7200\n");
write_file("$fixture/sys/class/power_supply/AC/type", "Mains\n");
write_file("$fixture/sys/class/power_supply/AC/online", "1\n");
write_file("$fixture/sys/class/thermal/thermal_zone0/type", "x86_pkg_temp\n");
write_file("$fixture/sys/class/thermal/thermal_zone0/temp", "54000\n");
write_file("$fixture/sys/class/hwmon/hwmon0/name", "coretemp\n");
write_file("$fixture/sys/class/hwmon/hwmon0/temp1_input", "60000\n");
write_file("$fixture/sys/class/hwmon/hwmon0/temp1_label", "Package id 0\n");
write_file("$fixture/sys/class/hwmon/hwmon0/fan1_input", "1200\n");
write_file("$fixture/sys/class/hwmon/hwmon0/fan1_label", "cpu_fan\n");
write_file("$fixture/sys/class/backlight/intel_backlight/brightness", "1200\n");
write_file("$fixture/sys/class/backlight/intel_backlight/max_brightness", "2000\n");
write_file("$fixture/proc/meminfo", "MemTotal: 16384000 kB\nMemAvailable: 8192000 kB\n");
write_file("$fixture/proc/loadavg", "0.42 0.51 0.60 2/100 1234\n");
write_file("$fixture/proc/uptime", "90061.00 1000.00\n");
write_file("$fixture/proc/sys/kernel/hostname", "table\n");
write_file("$fixture/proc/net/wireless", " wlan0: 0000   52.  -55.  -256        0        0        0        0        0        0\n");
write_file("$fixture/sys/class/net/wlan0/operstate", "up\n");
write_file("$fixture/sys/class/net/wlan0/address", "02:00:00:00:00:01\n");
write_file("$fixture/sys/class/net/wlan0/speed", "866\n");
write_file("$fixture/sys/class/net/eth0/operstate", "down\n");
write_file("$fixture/sys/bus/iio/devices/iio:device0/name", "accel_3d\n");
write_file("$fixture/sys/bus/iio/devices/iio:device0/in_accel_x_raw", "0\n");
write_file("$fixture/sys/bus/iio/devices/iio:device0/in_accel_y_raw", "0\n");
write_file("$fixture/sys/bus/iio/devices/iio:device0/in_accel_z_raw", "9806\n");
write_file("$fixture/sys/bus/iio/devices/iio:device0/in_accel_scale", "0.000598\n");

sub run_script {
	my (@args) = @_;
	my $pid = open(my $fh, '-|', $^X, $script, @args);
	die "could not run test script: $!" unless defined $pid;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	my $rc = $? >> 8;
	my $json = eval { JSON::PP::decode_json($out) };
	return ($rc, $json, $out);
}

# --- selftest ---------------------------------------------------------------
{
	my ($rc, $json) = run_script('--selftest');
	is($rc, 0, 'the sensor selftest exits cleanly');
	ok(ref $json eq 'HASH' && $json->{'ok'}, 'the sensor selftest reports ok');
	is_deeply($json->{'failed'}, [], 'no selftest checks failed');
}

# --- local fixture ----------------------------------------------------------
{
	my ($rc, $json) = run_script('--json', '--root', $fixture, '--no-tools');
	is($rc, 0, 'the fixture snapshot exits cleanly');
	ok($json->{'ok'}, 'the snapshot reports ok');
	is($json->{'hostname'}, 'table', 'the hostname comes from the fixture');
	is($json->{'host'}, 'local', 'a local read names itself local');
	my $r = $json->{'readings'};
	is($r->{'battery'}->{'ok'}, 1, 'battery is read');
	is($r->{'battery'}->{'percent'}, 82, 'battery percent');
	is($r->{'battery'}->{'status'}, 'Discharging', 'battery status');
	is($r->{'battery'}->{'plugged'}, 1, 'AC online is reported');
	is($r->{'battery'}->{'time_to_empty_min'}, 120, 'time left is converted to minutes');
	is($r->{'thermal'}->{'ok'}, 1, 'thermal is read');
	is($r->{'thermal'}->{'max_c'}, 60, 'the hottest sensor wins');
	is(scalar @{ $r->{'thermal'}->{'fans'} }, 1, 'a fan is reported');
	is($r->{'thermal'}->{'fans'}->[0]->{'rpm'}, 1200, 'fan speed');
	is($r->{'backlight'}->{'percent'}, 60, 'backlight percent');
	is($r->{'memory'}->{'used_percent'}, 50, 'memory percent');
	is($r->{'memory'}->{'total_mb'}, 16000, 'memory total');
	is($r->{'load'}->{'one'}, 0.42, 'load average');
	is($r->{'uptime'}->{'seconds'}, 90061, 'uptime seconds');
	is($r->{'wifi'}->{'available'}, 1, 'Wi-Fi is connected');
	is($r->{'wifi'}->{'interface'}, 'wlan0', 'Wi-Fi interface');
	is($r->{'wifi'}->{'rssi_dbm'}, -55, 'Wi-Fi signal');
	is($r->{'wifi'}->{'link_speed_mbps'}, 866, 'Wi-Fi link speed');
	is($r->{'iio'}->{'ok'}, 1, 'IIO sensors are read');
	ok(ref $r->{'iio'}->{'accelerometer'}->{'values'} eq 'ARRAY', 'accelerometer values are grouped');
	cmp_ok(abs($r->{'iio'}->{'accelerometer'}->{'values'}->[2] - 5.864), '<', 0.01,
		'the raw accelerometer value is scaled');
	is_deeply($json->{'missing'}, [], 'nothing is missing in the fixture');
}

# --- human report and list --------------------------------------------------
{
	my ($rc, $json, $out) = run_script('--root', $fixture, '--no-tools');
	is($rc, 0, 'the human report exits cleanly');
	like($out, qr/^host: this computer \(table\)/m, 'the human report names the host');
	like($out, qr/^Battery: 82% Discharging \(AC connected\), 120 min left/m,
		'the battery line is readable');
	like($out, qr/^Thermal: 60\.0 C max/m, 'the thermal line is readable');
	like($out, qr/^Backlight: 60%/m, 'the backlight line is readable');
}
{
	my ($rc, $json) = run_script('--list', '--json', '--root', $fixture, '--no-tools');
	is($rc, 0, 'the reading list exits cleanly');
	ok((grep { $_ eq 'battery' } @{ $json->{'readings'} || [] }), 'the list names battery');
	ok((grep { $_ eq 'iio' } @{ $json->{'readings'} || [] }), 'the list names iio');
}

# --- a host over a fake ssh -------------------------------------------------
my $fake = "$dir/fake-ssh";
write_file($fake, <<'SH');
#!/bin/sh
printf '%s\n' '{"ok":1,"host":"local","hostname":"table","readings":{"battery":{"ok":1,"percent":66}},"missing":[]}'
SH
chmod 0755, $fake;
{
	my ($rc, $json) = run_script('--json', '--host', 'table', '--ssh-command', $fake);
	is($rc, 0, 'a remote host exits cleanly');
	is($json->{'host'}, 'table', 'the ssh alias replaces the remote self name');
	is($json->{'readings'}->{'battery'}->{'percent'}, 66, 'the remote reading is returned');
}
{
	my ($rc, $json) = run_script('--json', '--host', 'table,laptop', '--ssh-command', $fake);
	is($rc, 0, 'two hosts exit cleanly');
	ok(ref $json->{'hosts'} eq 'ARRAY', 'two hosts answer with a host list');
	is(scalar @{ $json->{'hosts'} }, 2, 'both hosts are present');
	is_deeply([ map { $_->{'host'} } @{ $json->{'hosts'} } ], [ 'table', 'laptop' ],
		'the host list keeps the requested order');
}
{
	my $bad = "$dir/bad-ssh";
	write_file($bad, "#!/bin/sh\necho 'Permission denied' >&2\nexit 255\n");
	chmod 0755, $bad;
	my ($rc, $json) = run_script('--json', '--host', 'table', '--ssh-command', $bad);
	is($rc, 1, 'a refused ssh exits non-zero');
	is($json->{'ok'}, 0, 'a refused ssh reports ok 0');
	like($json->{'error'}, qr/Permission denied/, 'the ssh error is passed through');
}
{
	my ($rc, $json) = run_script('--json', '--host', 'bad;host');
	is($rc, 2, 'a host that is not a simple name is refused');
	is($json->{'error'}, 'no valid host', 'with a clear error');
}

done_testing();
