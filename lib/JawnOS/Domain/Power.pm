#!/usr/bin/perl
package subs;

# Power: the Power app's readings and its plan switch.
#
# One battery reading, one CPU reading, and the saved plan for each power source
# (mains and battery). The readings come from sysfs on a Linux machine (the live
# image, the desktop app and the Gou are all this path) and from the Android
# bridge on a phone. Changing the CPU is the one thing that writes: it goes
# through scripts/jawnos_power.pl, a fixed command set, so no request value ever
# reaches a shell and a machine without cpufreq is a fact rather than an error.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;
use Cwd ();
use File::Slurp qw(read_file write_file);
use Mojo::JSON qw(decode_json encode_json);

our $power_status_memo;

# The cable is read on every power-watch tick; the competing-daemon probe costs
# a helper run, so it rides a minute clock of its own. A plug-in is noticed on
# the next ten-second tick, and a daemon that started by itself within a minute.
our $power_manager_probed_at;

# A process start is not a boot: the boot id is unchanged and the applied row
# still matches. The sleep rules are not in that row, so the first tick after a
# start takes the plan once.
our $power_start_applied;

# The idle saver's screen-off duration, in minutes, and the offered waits.
our @power_idle_minutes = (1, 2, 5, 10, 15, 30);

# The sleep and display choices. Values are stored in minutes; 0 is Never.
# Each is a closed set, so a request value never reaches the helper unchecked.
our @power_screen_timeouts = (0, 1, 2, 5, 10, 15, 30);
our @power_sleep_timeouts = (0, 1, 2, 5, 10, 15, 30, 60);
our %power_lid_action_words = (
	suspend => 'suspend',
	suspend_lock => 'suspend-lock',
	hibernate => 'hibernate',
	hybrid_sleep => 'hybrid-sleep',
	poweroff => 'poweroff',
	ignore => 'ignore',
);
our %power_power_action_words = (
	suspend => 'suspend',
	suspend_lock => 'suspend-lock',
	hibernate => 'hibernate',
	hybrid_sleep => 'hybrid-sleep',
	poweroff => 'poweroff',
	ignore => 'ignore',
);
our %power_sleep_type_words = (
	suspend => 'suspend',
	hibernate => 'hibernate',
	hybrid_sleep => 'hybrid-sleep',
	suspend_then_hibernate => 'suspend-then-hibernate',
);

# The plans the app offers and the governor each prefers. The helper makes the
# final choice from the kernel's own list; on an EPP driver it keeps `powersave`
# for Performance and raises the energy preference, because the legacy
# performance governor pins every core and starves the graphics.
our %power_plan_defaults = (
	auto => { id => 'auto', governors => [], epp => '', turbo => undef, dynamic_boost => undef },
	saver => { id => 'saver', governors => [qw(powersave conservative ondemand schedutil)], epp => 'power', turbo => 0, dynamic_boost => 0 },
	balanced => { id => 'balanced', governors => [qw(schedutil ondemand powersave performance)], epp => 'balance_performance', turbo => 1, dynamic_boost => 0 },
	performance => { id => 'performance', governors => [qw(performance schedutil ondemand powersave)], epp => 'performance', turbo => 1, dynamic_boost => 1 },
);

sub power_sysfs_root {
	my $root = $ENV{'JAWNOS_POWER_SYSFS'} || '/sys';
	$root =~ s{/+$}{};
	return length $root ? $root : '/';
}

sub power_plan_valid {
	my ($plan) = @_;
	return (defined $plan && $power_plan_defaults{$plan}) ? 1 : 0;
}

sub power_timeout_valid {
	my ($value, $allowed) = @_;
	return 0 unless defined $value && $value =~ /^\d+$/;
	return (grep { $_ == $value } @{$allowed}) ? 1 : 0;
}

sub power_lid_action_valid {
	my ($action) = @_;
	return (defined $action && exists $power_lid_action_words{$action}) ? 1 : 0;
}

sub power_power_action_valid {
	my ($action) = @_;
	return (defined $action && exists $power_power_action_words{$action}) ? 1 : 0;
}

sub power_sleep_type_valid {
	my ($type) = @_;
	return (defined $type && exists $power_sleep_type_words{$type}) ? 1 : 0;
}

# shallow keeps the lid and the controller able to wake the machine (s2idle);
# deep saves the most power but not every firmware wakes from S3 on a lid open;
# auto leaves the kernel's own choice alone.
sub power_suspend_depth_valid {
	my ($depth) = @_;
	return (defined $depth && $depth =~ /^(?:shallow|deep|auto)$/) ? 1 : 0;
}

# Adaptive brightness is a phone's own automatic-brightness switch, kept per
# power profile as On or Off (yes/no).
sub power_adaptive_brightness_valid {
	my ($value) = @_;
	return (defined $value && $value =~ /^(?:yes|no)$/) ? 1 : 0;
}

# The thermal guard's ceiling and floor, and the boost switch's watt ceiling
# (0 means the platform peak).
sub power_thermal_target_valid {
	my ($value) = @_;
	return 0 unless defined $value && $value =~ /^\d+$/;
	return ($value >= 60 && $value <= 100) ? 1 : 0;
}

sub power_thermal_floor_valid {
	my ($value) = @_;
	return 0 unless defined $value && $value =~ /^\d+$/;
	return ($value >= 25 && $value <= 100) ? 1 : 0;
}

sub power_boost_watts_valid {
	my ($value) = @_;
	return 0 unless defined $value && $value =~ /^\d+$/;
	return $value <= 100 ? 1 : 0;
}

sub power_limit_clamp {
	my ($limit) = @_;
	$limit = 100 unless defined $limit && $limit =~ /^\d+$/;
	$limit += 0;
	$limit = 25 if $limit < 25;
	$limit = 100 if $limit > 100;
	return $limit;
}

sub power_limit_round {
	my ($limit) = @_;
	$limit = &power_limit_clamp($limit);
	$limit = int(($limit + 2) / 5) * 5;
	return &power_limit_clamp($limit);
}

# The pack's own charging ceiling, in whole percent. The app offers 50..100;
# the helper checks the same range again before it writes anything.
sub power_charge_valid {
	my ($end) = @_;
	return 0 unless defined $end && $end =~ /^\d+$/;
	$end += 0;
	return ($end >= 50 && $end <= 100) ? 1 : 0;
}

sub power_read {
	my ($path) = @_;
	my $value = '';
	if (open(my $fh, '<', $path)) {
		$value = <$fh> // '';
		close $fh;
		$value =~ s/\s+$//;
	}
	return $value;
}

# The kernel's per-boot identity. The CPU and sleep settings live in sysfs,
# which the firmware resets at boot, while the "last applied" row lives in the
# database and survives it. Comparing the two tells a stale row - one written
# for a kernel that is gone - from a plan this boot already holds.
sub power_boot_id {
	return $ENV{'JAWNOS_POWER_BOOT_ID'} if defined $ENV{'JAWNOS_POWER_BOOT_ID'};
	return &power_read('/proc/sys/kernel/random/boot_id');
}

sub power_number {
	my ($path) = @_;
	my $value = &power_read($path);
	return undef unless $value =~ /^-?\d+(?:\.\d+)?$/;
	return $value + 0;
}

sub power_mhz {
	my ($khz) = @_;
	return undef unless defined $khz;
	return int($khz / 1000 + 0.5);
}

sub power_command_path {
	my ($name) = @_;
	return undef unless defined $name && $name =~ /^[A-Za-z0-9._-]+$/;
	for my $dir (split /:/, ($ENV{'PATH'} // '/usr/bin:/bin')) {
		my $candidate = "$dir/$name";
		return $candidate if -x $candidate;
	}
	return undef;
}

sub power_platform {
	my $cpu = &power_cpu_read();
	return 'linux' if $cpu->{'supported'};
	my $root = &power_sysfs_root();
	return 'linux' if -d "$root/class/power_supply";
	return 'android' if (&subs::device_setter() || '') eq 'mobile';
	return 'unknown';
}

# A lithium pack's resting voltage is a usable second opinion when the fuel
# gauge has not learned its coulomb counter yet. The table is deliberately
# coarse: it is a displayed estimate, marked as one, not a calibration write.
our @POWER_OCV = (
	[4.20, 100], [4.12, 92], [4.05, 83], [4.00, 76], [3.95, 68],
	[3.90, 60], [3.85, 52], [3.80, 44], [3.75, 36], [3.70, 28],
	[3.65, 21], [3.60, 14], [3.50, 7], [3.40, 2], [3.30, 0],
);

sub power_ocv_percent {
	my ($voltage) = @_;
	return undef unless defined $voltage && $voltage > 0;
	return 100 if $voltage >= $POWER_OCV[0][0];
	return 0 if $voltage <= $POWER_OCV[-1][0];
	for my $i (0 .. $#POWER_OCV - 1) {
		my ($vhi, $phi) = @{ $POWER_OCV[$i] };
		my ($vlo, $plo) = @{ $POWER_OCV[$i + 1] };
		next unless $voltage <= $vhi && $voltage >= $vlo;
		return int($plo + ($voltage - $vlo) * ($phi - $plo) / ($vhi - $vlo) + 0.5);
	}
	return 0;
}

# The Gou puts its battery and charger on the rk818 PMIC, not on the rk817
# that also sits on the I2C bus (the rk817's gauge reports a different rail and
# called a charging pack "Discharging"). Mainline has no rk818-battery driver,
# so its registers are read directly, read-only, through i2cget. The percentage
# is the same coarse resting-voltage table, marked as an estimate.
sub power_rk818_byte {
	my ($tool, $bus, $addr, $reg) = @_;
	return undef unless defined $tool && length $tool;
	my $pid = open(my $fh, '-|', $tool, '-y', '-f', $bus, $addr, "0x$reg");
	return undef unless $pid;
	my $line = <$fh> // '';
	close $fh;
	return undef unless $line =~ /0x([0-9a-fA-F]{2})/;
	return hex($1);
}

sub power_rk818_read {
	return undef if $ENV{'JAWNOS_POWER_RK818_DISABLE'};
	my ($bus, $addr) = ('0', '0x1c');
	if (defined $ENV{'JAWNOS_POWER_RK818'} && length $ENV{'JAWNOS_POWER_RK818'}) {
		$bus = $ENV{'JAWNOS_POWER_RK818_BUS'} || $bus;
		$addr = $ENV{'JAWNOS_POWER_RK818_ADDR'} || $addr;
	}
	else {
		# The MFD driver owns the device, and its sysfs name says which PMIC it is.
		my ($dev) = grep { -d } glob('/sys/bus/i2c/devices/*-001c');
		return undef unless $dev;
		my $name = &power_read("$dev/name");
		return undef unless $name =~ /rk818/i;
		($bus) = $dev =~ m{/(\d+)-001c$};
		return undef unless defined $bus;
	}
	my $tool = $ENV{'JAWNOS_POWER_I2CGET'} || &power_command_path('i2cget');
	return undef unless defined $tool && -x $tool;
	my %r;
	for my $reg (qw(21 a0 c4 c5 d5 d6 d7 d8 bc bd)) {
		my $value = &power_rk818_byte($tool, $bus, $addr, $reg);
		return undef unless defined $value;
		$r{$reg} = $value;
	}

	my $vcalib0 = ($r{'d5'} << 8) | $r{'d6'};
	my $vcalib1 = ($r{'d7'} << 8) | $r{'d8'};
	my $k = $vcalib1 > $vcalib0 ? (4200 - 3000) * 1000 / ($vcalib1 - $vcalib0) : 1000;
	my $b = 4200 - ($k * $vcalib1) / 1000;
	my $mv = int(($k * (($r{'c4'} << 8) | $r{'c5'})) / 1000 + $b);
	return undef unless $mv >= 2500 && $mv <= 4600;

	my $raw_current = ($r{'bc'} << 8) | $r{'bd'};
	$raw_current -= 4096 if $raw_current & 0x0800;
	my $amps = $raw_current * 1506 / 1000 / 1000;

	my $state = ($r{'a0'} >> 4) & 0x07;
	my $status = $state == 4 ? 'full'
		: (($state == 1 || $state == 2 || $state == 3) ? 'charging'
		: ($state == 0 ? 'not charging' : 'unknown'));
	my $plug = ($r{'21'} & 0x40) ? 1 : 0;
	my $percentage = &power_ocv_percent($mv / 1000);
	$percentage = 100 if $state == 4;
	my $full = 4_000_000;
	my $now = int($full * $percentage / 100);

	my %b = (
		present => 1,
		source => 'rk818',
		percentage => $percentage,
		percentage_raw => $percentage,
		estimated => 1,
		status => $status,
		voltage => $mv / 1000,
		current => $amps,
		ac => $plug,
		cable => $plug,
		charge_full => $full,
		charge_now => $now,
		health => 'good',
	);
	if ($status eq 'charging' && $amps > 0 && $full > $now) {
		$b{'charge_eta'} = ($full - $now) / ($amps * 1_000_000);
	}
	elsif ($status eq 'discharging' && $amps < 0 && $now > 0) {
		$b{'discharge_eta'} = $now / (abs($amps) * 1_000_000);
	}
	return \%b;
}

# The rk818's percentage is a resting-voltage estimate. With the cable in, the
# charger holds the terminal near 4.2 V, so the same table would read full while
# the pack is still nearly empty. The last unplugged reading is the floor; the
# charging estimate below adds the current over time to that floor. The raw
# estimate is kept as percentage_ocv for the record. The cache is machine-local
# and survives a reboot, so a boot while plugged in does not invent a full pack.
our $power_last_discharge_saved_pct;

sub power_last_discharge {
	my $memo = eval { &subs::cache_get({ app => 'power', context => 'last_discharge' }) };
	return ref $memo eq 'HASH' ? $memo : {};
}

sub power_last_discharge_save {
	my ($percentage) = @_;
	return unless defined $percentage;
	return if defined $power_last_discharge_saved_pct && $power_last_discharge_saved_pct == $percentage;
	$power_last_discharge_saved_pct = $percentage;
	eval {
		&subs::cache_set(
			{ app => 'power', context => 'last_discharge', warranty => '-30d' },
			{ percentage => $percentage + 0, at => time },
		);
	};
}

# The charging estimate. The charger holds the terminal near 4.2 V, so the
# resting table cannot say how full the pack is; the last unplugged reading is
# the floor. On the first read of a session the terminal is not at that ceiling
# yet, and the resting table can raise the floor when the last reading was taken
# under load. A real charge then moves the display: the PMIC's current,
# integrated over the time since the last read, raises that floor. The running
# estimate is persisted, so a reboot while charging continues from it instead
# of falling back to the floor. Only the PMIC's full report sets 100%.
sub power_charging_state {
	my $memo = eval { &subs::cache_get({ app => 'power', context => 'charging' }) };
	return ref $memo eq 'HASH' ? $memo : {};
}

sub power_charging_save {
	my ($percentage, $at) = @_;
	return unless defined $percentage;
	eval {
		&subs::cache_set(
			{ app => 'power', context => 'charging', warranty => '-30d' },
			{ percentage => $percentage + 0, at => ($at // time()) + 0 },
		);
	};
}

sub power_charging_clear {
	eval { &subs::cache_delete({ app => 'power', context => 'charging' }); };
}

sub power_battery_charging_hold {
	my ($battery) = @_;
	return $battery unless ref $battery eq 'HASH' && ($battery->{'source'} || '') eq 'rk818';
	my $status = $battery->{'status'} || '';
	# A PMIC that says charging is on mains even if its plug bit is clear; the
	# low-battery guard must not shut a pack down while it is being charged.
	if ($status eq 'charging') {
		$battery->{'ac'} = 1;
		$battery->{'cable'} = 1;
	}
	if ($status eq 'full') {
		$battery->{'percentage'} = 100;
		$battery->{'percentage_held'} = 0;
		$battery->{'percentage_charging'} = 0;
		&power_last_discharge_save(100) if $battery->{'ac'};
		&power_charging_clear();
		return $battery;
	}
	if ($status eq 'charging' || $battery->{'ac'}) {
		my $last = &power_last_discharge();
		my $held = $last->{'percentage'};
		my $ocv = $battery->{'percentage'};
		$held = $ocv if defined $ocv && (!defined $held || $ocv < $held);
		if (defined $held) {
			my $now = time();
			my $full = $battery->{'charge_full'} || 4_000_000;
			my $state = &power_charging_state();
			my $saved = $state->{'percentage'};
			my $saved_at = $state->{'at'};
			# On the first read of a charging session the terminal voltage has
			# not been pulled to the charger's CV ceiling yet; below 4.05 V the
			# resting table is a better floor than a load-drooped last reading.
			my $voltage = $battery->{'voltage'} || 0;
			if ((!defined $saved || !defined $saved_at)
				&& defined $ocv && $voltage > 0 && $voltage < 4.05 && $ocv > $held) {
				$held = $ocv;
			}
			if (defined $saved && defined $saved_at && $saved >= $held) {
				$held = $saved;
				my $dt = $now - $saved_at;
				$dt = 0 if $dt < 0 || $dt > 6 * 3600;
				my $amps = $battery->{'current'} || 0;
				if ($amps > 0 && $dt > 0 && $full > 0) {
					my $added = $amps * $dt / 3600 * 1_000_000;
					$held += $added / $full * 100;
				}
			}
			$held = 100 if $held > 100;
			$held = $ocv if defined $ocv && $ocv < $held;
			my $pct = int($held + 0.5);
			$battery->{'percentage'} = $pct;
			$battery->{'percentage_ocv'} = $ocv if defined $ocv;
			$battery->{'percentage_held'} = 1;
			$battery->{'percentage_charging'} = 1;
			my $now_charge = int($full * $pct / 100);
			$battery->{'charge_now'} = $now_charge;
			delete $battery->{'discharge_eta'};
			my $amps = $battery->{'current'} || 0;
			if ($amps > 0 && $full > $now_charge) {
				$battery->{'charge_eta'} = ($full - $now_charge) / ($amps * 1_000_000);
			}
			else { delete $battery->{'charge_eta'}; }
			&power_charging_save($held, $now);
		}
		return $battery;
	}
	&power_last_discharge_save($battery->{'percentage'}) unless $battery->{'ac'};
	&power_charging_clear() unless $battery->{'ac'};
	delete $battery->{'percentage_held'};
	delete $battery->{'percentage_charging'};
	return $battery;
}

# Read the battery directly. On a Linux machine this is cheap and exact; on a
# phone sysfs is often denied, so the bridge's battery.status is the fallback.
# The bridge is not asked on a machine that is plainly not a phone: a desktop
# with no pack should not wait five seconds for a bridge that is not there.
sub power_battery_read {
	my $rk818 = &power_rk818_read();
	return &power_battery_charging_hold($rk818) if ref $rk818 eq 'HASH';
	my $root = &power_sysfs_root();
	my @supply = grep { -d } glob("$root/class/power_supply/*");
	my ($battery) = grep {
		my $type = lc(&power_read("$_/type"));
		$type eq 'battery' || -e "$_/capacity"
	} @supply;

	if ($battery) {
		my %b = (present => 1, source => 'sysfs');
		$b{'percentage'} = &power_number("$battery/capacity");
		$b{'status'} = lc(&power_read("$battery/status"));
		$b{'health'} = lc(&power_read("$battery/health"));
		$b{'technology'} = &power_read("$battery/technology");
		my $temp = &power_number("$battery/temp");
		$b{'temperature'} = defined $temp ? $temp / 10 : undef;
		my $volt = &power_number("$battery/voltage_now");
		$volt = &power_number("$battery/voltage_avg") unless defined $volt;
		$b{'voltage'} = defined $volt ? $volt / 1_000_000 : undef;
		my $cur = &power_number("$battery/current_now");
		$cur = &power_number("$battery/current_avg") unless defined $cur;
		$b{'current'} = defined $cur ? $cur / 1_000_000 : undef;
		# A gauge that has not learned its full charge reports 0 or 1 while the
		# pack is plainly holding a voltage. Show the resting-voltage estimate
		# instead, and say it is an estimate, so the launcher is not stuck at 0%.
		if (defined $b{'percentage'} && $b{'percentage'} <= 1 && defined $b{'voltage'} && $b{'voltage'} >= 3.30) {
			my $guess = &power_ocv_percent($b{'voltage'});
			if (defined $guess) {
				$b{'percentage_raw'} = $b{'percentage'};
				$b{'percentage'} = $guess;
				$b{'estimated'} = 1;
			}
		}
		my $pow = &power_number("$battery/power_now");
		$b{'power'} = defined $pow ? $pow / 1_000_000 : undef;
		$b{'energy_now'} = &power_number("$battery/energy_now");
		$b{'energy_full'} = &power_number("$battery/energy_full");
		$b{'charge_now'} = &power_number("$battery/charge_now");
		$b{'charge_full'} = &power_number("$battery/charge_full");
		$b{'ac'} = &power_ac_online(\@supply, \%b) ? 1 : 0;
		# A charger can put 5 V on the input while the PMIC's plug-in status
		# stays off (the Gou's cable did exactly that). The cable is worth
		# reporting even when the pack is not charging, so the panel can say
		# "cable connected, not charging" instead of hiding the supply.
		for my $dir (@supply) {
			next if lc(&power_read("$dir/type")) eq 'battery';
			next if &power_read("$dir/online") eq '1';
			my $vin = &power_number("$dir/voltage_avg");
			$vin = &power_number("$dir/voltage_now") unless defined $vin;
			$b{'cable'} = 1 if defined $vin && $vin > 4_500_000;
		}
		# The pack's own gauge is the honest rate: energy over power, or charge
		# over current. Both are kept in the gauge's units so no conversion can
		# drift, and a charging pack's remaining time is the other half.
		my ($now_u, $full_u, $rate_u);
		if (defined $b{'energy_now'} && defined $b{'energy_full'} && $b{'energy_full'} > 0
			&& defined $b{'power'} && $b{'power'} > 0) {
			($now_u, $full_u, $rate_u) = ($b{'energy_now'}, $b{'energy_full'}, $b{'power'} * 1_000_000);
		}
		elsif (defined $b{'charge_now'} && defined $b{'charge_full'} && $b{'charge_full'} > 0
			&& defined $b{'current'} && $b{'current'} != 0) {
			($now_u, $full_u, $rate_u) = ($b{'charge_now'}, $b{'charge_full'}, abs($b{'current'}) * 1_000_000);
		}
		if (defined $now_u && defined $full_u && defined $rate_u && $rate_u > 0) {
			if ($b{'status'} eq 'charging' && $full_u > $now_u) {
				$b{'charge_eta'} = ($full_u - $now_u) / $rate_u;
			}
			elsif ($b{'status'} eq 'discharging' && $now_u > 0) {
				$b{'discharge_eta'} = $now_u / $rate_u;
			}
		}
		return \%b;
	}

	return { present => 0, source => 'none', ac => 0 }
		unless $ENV{'JAWNOS_POWER_SYSFS'} || (&subs::device_setter() || '') eq 'mobile';

	my $sample = eval { &subs::battery_sample() };
	return { present => 0, source => 'none', ac => 0 } unless ref $sample eq 'HASH' && defined $sample->{'percentage'};
	my $plugged = lc($sample->{'plugged'} || '');
	my $status = lc($sample->{'status'} || '');
	return {
		present => 1,
		source => 'bridge',
		percentage => $sample->{'percentage'} + 0,
		status => $status,
		health => $sample->{'health'} || '',
		temperature => $sample->{'temperature'},
		voltage => $sample->{'voltage'},
		current => $sample->{'current'},
		power => $sample->{'power'},
		plugged => $plugged,
		# Android spells an unplugged cable "UNPLUGGED"; a non-empty string is
		# not the same as a cable. Only a plugged word or a charging status is AC.
		ac => ((length $plugged && $plugged !~ /^(?:unplugged|none|unknown)$/)
			|| $status eq 'charging' || $status eq 'full') ? 1 : 0,
		charge_eta => $sample->{'charge_eta'},
		discharge_eta => $sample->{'discharge_eta'},
		capacity_mah => $sample->{'capacity_mah'},
		stale => $sample->{'stale'},
		stale_age => $sample->{'stale_age'},
	};
}

sub power_ac_online {
	my ($supply, $battery) = @_;
	$supply ||= [ grep { -d } glob(&power_sysfs_root() . '/class/power_supply/*') ];
	foreach my $dir ( @{$supply} ) {
		my $type = lc(&power_read("$dir/type"));
		next if $type eq 'battery';
		my $online = &power_read("$dir/online");
		return 1 if $online eq '1';
	}
	my $status = lc($battery->{'status'} || '');
	return 1 if $status eq 'charging' || $status eq 'full';
	return 0;
}

# One clock domain is one policy; older kernels keep the files under cpu0.
sub power_cpu_policies {
	my $root = &power_sysfs_root();
	my @dirs = grep { -d } glob("$root/devices/system/cpu/cpufreq/policy*");
	@dirs = grep { -d } glob("$root/devices/system/cpu/cpu*/cpufreq") unless @dirs;
	my (%seen, @out);
	for my $dir (@dirs) {
		my $real = eval { Cwd::realpath($dir) } || $dir;
		next if $seen{$real}++;
		push @out, $dir;
	}
	return @out;
}

# The RAPL package domains, picked by name so a machine whose intel-rapl:0 is
# psys still finds the CPU's own limit. A laptop often exposes both the MSR
# domain (intel-rapl:0) and an MMIO mirror (intel-rapl-mmio:0); the embedded
# controller enforces the MMIO one, so the effective limit is the lowest of the
# domains and the boost switch has to raise all of them.
sub power_rapl_domains {
	my $root = &power_sysfs_root();
	my (%seen, @out);
	for my $pattern ("$root/class/powercap/intel-rapl:*", "$root/class/powercap/intel-rapl-mmio:*") {
		for my $dir (sort glob($pattern)) {
			next unless -d $dir;
			next unless &power_read("$dir/name") =~ /^package-/;
			next unless -e "$dir/constraint_0_power_limit_uw" && -e "$dir/constraint_1_power_limit_uw";
			my $real = eval { Cwd::realpath($dir) } || $dir;
			next if $seen{$real}++;
			push @out, $dir;
		}
	}
	return @out;
}

# The first package domain, kept for callers that only need one reading.
sub power_rapl_package {
	my @domains = &power_rapl_domains();
	return @domains ? $domains[0] : undef;
}

sub power_cpu_read {
	my @policy = &power_cpu_policies();
	my $root = &power_sysfs_root();
	my $cpu = {
		supported => (@policy ? 1 : 0),
		policies => scalar(@policy),
		governor => '',
		governors => [],
		epp => '',
		epp_available => [],
		driver => '',
		turbo => undef,
		turbo_control => '',
		dynamic_boost => undef,
		cur_mhz => undef,
		min_mhz => undef,
		max_mhz => undef,
		hardware_max_mhz => undef,
		# The firmware's fan and power-sharing profile is not part of cpufreq, so
		# it is read before the policy check: a machine with no governor can still
		# report one, and a plan still sets it when it exists.
		firmware_profile => &power_read("$root/firmware/acpi/platform_profile"),
		firmware_profiles => [ grep { length } split /\s+/, &power_read("$root/firmware/acpi/platform_profile_choices") ],
		power_limit_supported => 0,
		power_limit_pl1 => undef,
		power_limit_pl2 => undef,
		power_limit_peak => undef,
		power_limit_domains => [],
		temp_c => undef,
		fan_rpm => undef,
		fan_label => '',
		fan_pwm => 0,
		thermal_policy => undef,
	};
	# The effective limit is the lowest PL1 any package domain enforces: a laptop
	# that exposes both the MSR and MMIO domains is held by whichever is smaller.
	my @rapl = &power_rapl_domains();
	if (@rapl) {
		my (@pl1, @pl2, @peak, @keys);
		for my $dir (@rapl) {
			my $a = &power_number("$dir/constraint_0_power_limit_uw");
			my $b = &power_number("$dir/constraint_1_power_limit_uw");
			push @pl1, $a if defined $a;
			push @pl2, $b if defined $b;
			my $c = &power_number("$dir/constraint_2_power_limit_uw");
			push @peak, $c if defined $c;
			(my $key = $dir) =~ s{.*/}{};
			push @keys, $key;
		}
		if (@pl1 && @pl2) {
			$cpu->{'power_limit_supported'} = 1;
			$cpu->{'power_limit_pl1'} = (sort { $a <=> $b } @pl1)[0];
			$cpu->{'power_limit_pl2'} = (sort { $a <=> $b } @pl2)[0];
			$cpu->{'power_limit_peak'} = (sort { $a <=> $b } @peak)[0] if @peak;
			$cpu->{'power_limit_domains'} = \@keys;
		}
	}
	# The package sensor and the EC fan are not cpufreq; read them before the
	# policy check so a machine with no governor still reports its heat.
	my ($temp, $fan_rpm, $fan_label, $fan_pwm);
	for my $dir (sort glob("$root/class/hwmon/hwmon*")) {
		my $name = &power_read("$dir/name");
		if ($name eq 'coretemp' && !defined $temp) {
			$temp = &power_number("$dir/temp1_input");
		}
		elsif ($name eq 'asus') {
			$fan_rpm = &power_number("$dir/fan1_input");
			$fan_label = &power_read("$dir/fan1_label");
			$fan_pwm = -e "$dir/pwm1" ? 1 : 0;
		}
	}
	if (!defined $temp) {
		for my $zone (sort glob("$root/class/thermal/thermal_zone*")) {
			next unless &power_read("$zone/type") eq 'x86_pkg_temp';
			$temp = &power_number("$zone/temp");
			last;
		}
	}
	$cpu->{'temp_c'} = defined $temp ? int($temp / 1000 + 0.5) : undef;
	$cpu->{'fan_rpm'} = $fan_rpm;
	$cpu->{'fan_label'} = $fan_label;
	$cpu->{'fan_pwm'} = $fan_pwm ? 1 : 0;
	my $policy = &power_read("$root/devices/platform/asus-nb-wmi/throttle_thermal_policy");
	$cpu->{'thermal_policy'} = $policy =~ /^\d+$/ ? $policy + 0 : undef;
	return $cpu unless @policy;
	my $first = $policy[0];
	$cpu->{'governor'} = &power_read("$first/scaling_governor");
	$cpu->{'governors'} = [ grep { length } split /\s+/, &power_read("$first/scaling_available_governors") ];
	$cpu->{'driver'} = &power_read("$first/scaling_driver");
	$cpu->{'epp'} = &power_read("$first/energy_performance_preference");
	$cpu->{'epp_available'} = [ grep { length } split /\s+/, &power_read("$first/energy_performance_available_preferences") ];
	my $no_turbo = "$root/devices/system/cpu/intel_pstate/no_turbo";
	my $boost = "$root/devices/system/cpu/cpufreq/boost";
	if (-e $no_turbo) {
		$cpu->{'turbo_control'} = 'intel_pstate/no_turbo';
		$cpu->{'turbo'} = &power_read($no_turbo) eq '1' ? 0 : 1;
	}
	elsif (-e $boost) {
		$cpu->{'turbo_control'} = 'cpufreq/boost';
		$cpu->{'turbo'} = &power_read($boost) eq '0' ? 0 : 1;
	}
	my $dynamic = "$root/devices/system/cpu/intel_pstate/hwp_dynamic_boost";
	$cpu->{'dynamic_boost'} = &power_read($dynamic) eq '1' ? 1 : 0 if -e $dynamic;
	my ($cur, $n, $min, $max, $hardware_max);
	for my $dir (@policy) {
		my $khz = &power_number("$dir/scaling_cur_freq");
		if (defined $khz && $khz > 0) { $cur += $khz; $n++; }
		my $policy_min = &power_number("$dir/scaling_min_freq");
		$policy_min = &power_number("$dir/cpuinfo_min_freq") unless defined $policy_min;
		if (defined $policy_min) { $min = $policy_min if !defined $min || $policy_min < $min; }
		my $policy_max = &power_number("$dir/scaling_max_freq");
		$policy_max = &power_number("$dir/cpuinfo_max_freq") unless defined $policy_max;
		if (defined $policy_max) { $max = $policy_max if !defined $max || $policy_max > $max; }
		my $hard = &power_number("$dir/cpuinfo_max_freq");
		if (defined $hard) { $hardware_max = $hard if !defined $hardware_max || $hard > $hardware_max; }
	}
	$cpu->{'cur_mhz'} = $n ? int(($cur / $n) / 1000 + 0.5) : undef;
	$cpu->{'min_mhz'} = &power_mhz($min);
	$cpu->{'max_mhz'} = &power_mhz($max);
	$cpu->{'hardware_max_mhz'} = &power_mhz($hardware_max);
	return $cpu;
}

sub power_plan_options {
	return [ map { {
		id => $_,
		governor => $power_plan_defaults{$_}->{'epp'} ? $power_plan_defaults{$_}->{'governors'}->[0] : '',
		epp => $power_plan_defaults{$_}->{'epp'},
		turbo => $power_plan_defaults{$_}->{'turbo'},
		dynamic_boost => $power_plan_defaults{$_}->{'dynamic_boost'},
	} } qw(auto saver balanced performance) ];
}

sub power_default_config {
	return {
		auto => 1,
		manage => 1,
		ac => { plan => 'balanced', limit => 100, boost => 0 },
		battery => { plan => 'saver', limit => 70, boost => 0 },
		# On a computer or a controller the low-battery guard warns at ten percent
		# and shuts down cleanly at five. A phone keeps Android's own handling, so
		# the toggle is not drawn there; the stored switch is harmless either way.
		guard => { enabled => 1, warn => 10, shutdown => 5 },
		# The thermal guard stays off until the person chooses a target: an idle
		# laptop already runs warm, so a careless default would cap the CPU.
		thermal => { enabled => 0, target_c => 90, floor_pct => 50 },
		# 0 means the platform peak; a 45 W adapter can set a lower ceiling.
		boost_watts => 0,
		sleep => {
			screen_timeout => 0,
			sleep_timeout => 0,
			lid_action => 'suspend',
			power_action => 'poweroff',
			sleep_type => 'suspend',
			suspend_depth => 'shallow',
			adaptive_brightness => 'no',
		},
		idle => { enabled => 1, minutes => 10 },
		# After the screen has been off this long, apply Power saver and put
		# the saved plan back when the screen wakes. A phone also turns on
		# Android's battery saver and the house's phone saver.
		# end is 0 until the person chooses a ceiling; the pack is left alone.
		charge => { end => 0 },
		# Older rows stored the OEM pair here; the helper now keeps the boot pair
		# of every RAPL domain in /run. The field is kept so a carried config is
		# still cleaned rather than dropped.
		power_limit => {},
		profiles => {},
	};
}

# The guard's two percentages are whole numbers. A value that is missing or
# outside the useful range falls back, so an old or hand-edited config cannot
# make a laptop shut down at 0% or at 80%.
sub power_guard_percent {
	my ($value, $default) = @_;
	return $default unless defined $value && $value =~ /^\d+$/;
	$value += 0;
	return 3 if $value < 3;
	return 50 if $value > 50;
	return $value;
}

sub power_config_clean {
	my ($config) = @_;
	my $clean = &power_default_config();
	return $clean unless ref $config eq 'HASH';
	$clean->{'auto'} = $config->{'auto'} ? 1 : 0 if exists $config->{'auto'};
	$clean->{'manage'} = $config->{'manage'} ? 1 : 0 if exists $config->{'manage'};
	my $thermal = $config->{'thermal'};
	if (ref $thermal eq 'HASH') {
		$clean->{'thermal'}->{'enabled'} = $thermal->{'enabled'} ? 1 : 0 if exists $thermal->{'enabled'};
		$clean->{'thermal'}->{'target_c'} = $thermal->{'target_c'} + 0
			if &power_thermal_target_valid($thermal->{'target_c'});
		$clean->{'thermal'}->{'floor_pct'} = $thermal->{'floor_pct'} + 0
			if &power_thermal_floor_valid($thermal->{'floor_pct'});
	}
	$clean->{'boost_watts'} = $config->{'boost_watts'} + 0
		if &power_boost_watts_valid($config->{'boost_watts'});
	my $guard = $config->{'guard'};
	if (ref $guard eq 'HASH') {
		$clean->{'guard'}->{'enabled'} = $guard->{'enabled'} ? 1 : 0 if exists $guard->{'enabled'};
		my $warn = &power_guard_percent($guard->{'warn'}, 10);
		my $shutdown = &power_guard_percent($guard->{'shutdown'}, 5);
		$shutdown = $warn - 1 if $shutdown >= $warn;
		$clean->{'guard'}->{'warn'} = $warn;
		$clean->{'guard'}->{'shutdown'} = $shutdown;
	}
	for my $source (qw(ac battery)) {
		my $entry = $config->{$source};
		next unless ref $entry eq 'HASH';
		$clean->{$source}->{'plan'} = $entry->{'plan'} if &power_plan_valid($entry->{'plan'});
		$clean->{$source}->{'limit'} = &power_limit_round($entry->{'limit'}) if exists $entry->{'limit'};
		$clean->{$source}->{'boost'} = $entry->{'boost'} ? 1 : 0 if exists $entry->{'boost'};
	}
	my $power_limit = $config->{'power_limit'};
	if (ref $power_limit eq 'HASH') {
		for my $key (qw(pl1 pl2)) {
			next unless defined $power_limit->{$key} && $power_limit->{$key} =~ /^\d+$/ && $power_limit->{$key} > 0;
			$clean->{'power_limit'}->{$key} = $power_limit->{$key} + 0;
		}
	}
	# The ceiling is a choice, not a reading. Storing it is what lets a boot - or
	# a competing daemon that restores the firmware's 100% - be put back.
	my $charge = $config->{'charge'};
	$clean->{'charge'}->{'end'} = $charge->{'end'} + 0
		if ref $charge eq 'HASH' && &power_charge_valid($charge->{'end'});
	my $sleep = $config->{'sleep'};
	if (ref $sleep eq 'HASH') {
		$clean->{'sleep'}->{'screen_timeout'} = $sleep->{'screen_timeout'} + 0
			if exists $sleep->{'screen_timeout'} && &power_timeout_valid($sleep->{'screen_timeout'}, \@power_screen_timeouts);
		$clean->{'sleep'}->{'sleep_timeout'} = $sleep->{'sleep_timeout'} + 0
			if exists $sleep->{'sleep_timeout'} && &power_timeout_valid($sleep->{'sleep_timeout'}, \@power_sleep_timeouts);
		$clean->{'sleep'}->{'lid_action'} = $sleep->{'lid_action'}
			if &power_lid_action_valid($sleep->{'lid_action'});
		$clean->{'sleep'}->{'power_action'} = $sleep->{'power_action'}
			if &power_power_action_valid($sleep->{'power_action'});
		$clean->{'sleep'}->{'sleep_type'} = $sleep->{'sleep_type'}
			if &power_sleep_type_valid($sleep->{'sleep_type'});
		$clean->{'sleep'}->{'suspend_depth'} = $sleep->{'suspend_depth'}
			if &power_suspend_depth_valid($sleep->{'suspend_depth'});
		$clean->{'sleep'}->{'adaptive_brightness'} = $sleep->{'adaptive_brightness'}
			if &power_adaptive_brightness_valid($sleep->{'adaptive_brightness'});
	}
	my $idle = $config->{'idle'};
	if (ref $idle eq 'HASH') {
		$clean->{'idle'}->{'enabled'} = $idle->{'enabled'} ? 1 : 0 if exists $idle->{'enabled'};
		$clean->{'idle'}->{'minutes'} = $idle->{'minutes'} + 0
			if exists $idle->{'minutes'} && &power_timeout_valid($idle->{'minutes'}, \@power_idle_minutes);
	}
	# A profile is only present when the person changed it. Each kept block is
	# complete: the fallback fills any key the profile did not name.
	my $profiles = $config->{'profiles'};
	if (ref $profiles eq 'HASH') {
		for my $plan (keys %{$profiles}) {
			next unless &power_plan_valid($plan);
			my $entry = $profiles->{$plan};
			next unless ref $entry eq 'HASH';
			my $block = { %{ $clean->{'sleep'} } };
			$block->{'screen_timeout'} = $entry->{'screen_timeout'} + 0
				if exists $entry->{'screen_timeout'} && &power_timeout_valid($entry->{'screen_timeout'}, \@power_screen_timeouts);
			$block->{'sleep_timeout'} = $entry->{'sleep_timeout'} + 0
				if exists $entry->{'sleep_timeout'} && &power_timeout_valid($entry->{'sleep_timeout'}, \@power_sleep_timeouts);
			$block->{'lid_action'} = $entry->{'lid_action'}
				if &power_lid_action_valid($entry->{'lid_action'});
			$block->{'power_action'} = $entry->{'power_action'}
				if &power_power_action_valid($entry->{'power_action'});
			$block->{'sleep_type'} = $entry->{'sleep_type'}
				if &power_sleep_type_valid($entry->{'sleep_type'});
			$block->{'suspend_depth'} = $entry->{'suspend_depth'}
				if &power_suspend_depth_valid($entry->{'suspend_depth'});
			$block->{'adaptive_brightness'} = $entry->{'adaptive_brightness'}
				if &power_adaptive_brightness_valid($entry->{'adaptive_brightness'});
			$clean->{'profiles'}{$plan} = $block;
		}
	}
	return $clean;
}

sub power_config {
	my $file = $ENV{'JAWNOS_POWER_CONFIG_FILE'};
	if (defined $file && length $file) {
		my $text = eval { read_file($file) };
		my $stored = $text ? eval { decode_json($text) } : undef;
		return &power_config_clean($stored);
	}
	my $stored = &subs::cache_get({ app => 'power', context => 'config' });
	return &power_config_clean($stored);
}

sub power_config_save {
	my ($config) = @_;
	my $clean = &power_config_clean($config);
	my $file = $ENV{'JAWNOS_POWER_CONFIG_FILE'};
	if (defined $file && length $file) {
		eval { write_file($file, encode_json($clean)) };
		return $clean;
	}
	&subs::cache_set({ app => 'power', context => 'config', warranty => '-1y' }, $clean);
	return $clean;
}

sub power_last_applied {
	my $file = $ENV{'JAWNOS_POWER_STATE_FILE'};
	if (defined $file && length $file) {
		my $text = eval { read_file($file) };
		my $stored = $text ? eval { decode_json($text) } : undef;
		return ref $stored eq 'HASH' ? $stored : {};
	}
	my $stored = &subs::cache_get({ app => 'power', context => 'applied' });
	return ref $stored eq 'HASH' ? $stored : {};
}

sub power_last_applied_save {
	my ($state) = @_;
	my $file = $ENV{'JAWNOS_POWER_STATE_FILE'};
	if (defined $file && length $file) {
		eval { write_file($file, encode_json($state)) };
		return $state;
	}
	&subs::cache_set({ app => 'power', context => 'applied', warranty => '-1y' }, $state);
	return $state;
}

# The idle saver's state: when the screen was first seen off, and the override
# currently in effect. It lives in a cache row (or the test's file) so a
# restart does not reset the ten-minute clock or forget a temporary saver.
sub power_idle_state {
	my $file = $ENV{'JAWNOS_POWER_IDLE_FILE'};
	if (defined $file && length $file) {
		my $text = eval { read_file($file) };
		my $stored = $text ? eval { decode_json($text) } : undef;
		return ref $stored eq 'HASH' ? $stored : {};
	}
	my $stored = ($_subs_provides->('cache_get'))
		? eval { &subs::cache_get({ app => 'power', context => 'idle' }) }
		: undef;
	return ref $stored eq 'HASH' ? $stored : {};
}

sub power_idle_state_save {
	my ($state) = @_;
	$state = {} unless ref $state eq 'HASH';
	my $file = $ENV{'JAWNOS_POWER_IDLE_FILE'};
	if (defined $file && length $file) {
		eval { write_file($file, encode_json($state)) };
		return $state;
	}
	eval { &subs::cache_set({ app => 'power', context => 'idle', warranty => '-7d' }, $state) }
		if $_subs_provides->('cache_set');
	return $state;
}

# The house phone saver's marker. Other workers (the utility scheduler and the
# LAN loops) check one file instead of reading the database on every wake; the
# power watch refreshes it about once a minute, so a stopped tree lets it go
# stale instead of leaving the phone slow forever.
sub power_saver_marker_path {
	return $ENV{'JAWNOS_POWER_SAVER_FILE'} if defined $ENV{'JAWNOS_POWER_SAVER_FILE'} && length $ENV{'JAWNOS_POWER_SAVER_FILE'};
	my $pres = eval { &subs::home('~/.president') } || '';
	return length $pres ? "$pres/power_phone_saver" : '';
}

sub power_phone_saver_active {
	my $path = &power_saver_marker_path();
	return 0 unless length $path && -e $path;
	my $mtime = (stat($path))[9] || 0;
	return 0 unless $mtime;
	my $now = time();
	return ($now >= $mtime && $now - $mtime <= 180) ? 1 : 0;
}

sub power_phone_saver_mark {
	my ($on) = @_;
	my $path = &power_saver_marker_path();
	return 0 unless length $path;
	if ($on) {
		my $mtime = -e $path ? ((stat($path))[9] || 0) : 0;
		if (!$mtime || time() - $mtime >= 60) {
			eval { write_file($path, time() . "\n") };
		}
		return 1;
	}
	eval { unlink $path } if -e $path;
	return 0;
}

# How long a background loop should sleep between turns: the phone saver
# stretches it while the handset is saving power.
sub power_phone_saver_delay {
	my ($seconds) = @_;
	$seconds = 0 unless defined $seconds && $seconds > 0;
	return $seconds unless &power_phone_saver_active();
	return $seconds * 4;
}

# Whether this machine's screen is off. A phone answers through the app's
# device.state; a Linux machine asks the helper's X11 probe (DPMS state).
# Unsupported is a fact, not a failure: the idle saver simply does not run.
sub power_idle_probe {
	my $mobile = (&subs::device_setter() || '') eq 'mobile';
	if ($mobile) {
		my $state = eval { &subs::device_call('device.state', {}, 2) };
		return { ok => 1, supported => 0, method => 'phone', reason => 'the phone state is unavailable' }
			unless ref $state eq 'HASH' && exists $state->{'screen_on'};
		return {
			ok => 1,
			supported => 1,
			method => 'phone',
			screen_off => $state->{'screen_on'} ? 0 : 1,
			battery_saver => $state->{'battery_saver'} ? 1 : 0,
			media_playing => $state->{'media_playing'} ? 1 : 0,
		};
	}
	my $answer = &power_helper('idle');
	return {
		ok => 1,
		supported => 0,
		method => 'x11',
		reason => (ref $answer eq 'HASH' && $answer->{'reason'}) ? $answer->{'reason'} : 'the screen state is unavailable',
	} unless ref $answer eq 'HASH' && $answer->{'ok'} && $answer->{'supported'};
	return {
		ok => 1,
		supported => 1,
		method => $answer->{'method'} || 'x11',
		screen_off => $answer->{'screen_off'} ? 1 : 0,
		idle_ms => $answer->{'idle_ms'},
		media_playing => $answer->{'media_playing'} ? 1 : 0,
	};
}

# Android's battery saver through the app bridge. The app answers unsupported
# on an older build or without WRITE_SECURE_SETTINGS; the JawnOS phone saver
# still applies, and the next wake restores only the system saver JawnOS set.
sub power_phone_battery_saver_set {
	my ($enabled) = @_;
	my $answer = eval { &subs::device_call('power.battery_saver', { enabled => $enabled ? 1 : 0 }, 3) };
	return { ok => 0, supported => 0, error => 'the phone bridge did not answer' }
		unless ref $answer eq 'HASH';
	my $now = $answer->{'battery_saver'};
	return {
		ok => $answer->{'ok'} ? 1 : 0,
		supported => exists $answer->{'supported'} ? ($answer->{'supported'} ? 1 : 0) : ($answer->{'ok'} ? 1 : 0),
		battery_saver => defined $now ? ($now ? 1 : 0) : ($enabled ? 1 : 0),
		changed => $answer->{'changed'} ? 1 : 0,
		error => $answer->{'error'} || '',
	};
}

# Write one CPU plan without the sleep, lid, takeover or charge side effects
# that belong to a saved plan switch. Used by the idle override and its restore.
sub power_apply_plan_cpu {
	my ($source, $plan, $limit, $boost, $idle) = @_;
	$source = 'battery' unless defined $source && $source eq 'ac';
	$plan = 'auto' unless &power_plan_valid($plan);
	$limit = &power_limit_round($limit);
	$boost = defined $boost ? ($boost ? 1 : 0) : 0;
	my $answer = &power_helper('apply', $plan, $limit);
	$answer = { ok => 0, error => 'the power helper failed' } unless ref $answer eq 'HASH';
	my $state = {
		at => &subs::rightNow(),
		source => $source,
		plan => $plan,
		limit => $limit,
		boost => $boost,
		boot => &power_boot_id(),
		ok => $answer->{'ok'} ? 1 : 0,
		error => $answer->{'error'} || '',
		supported => exists $answer->{'supported'} ? ($answer->{'supported'} ? 1 : 0) : 1,
		idle => $idle ? 1 : 0,
	};
	&power_last_applied_save($state);
	return ($answer, $state);
}

# Apply the temporary saver for one source. On a phone this is Android's
# battery saver plus the house phone-saver marker; on a computer it is the
# saver CPU plan with the source's saved limit kept.
sub power_idle_apply_saver {
	my ($config, $source, $wanted, $state, $probe, $mobile, $battery) = @_;
	my $now = &subs::rightNow();
	my $since = ($state->{'screen_off_since'} || 0) ? $state->{'screen_off_since'} + 0 : $now;
	if ($mobile) {
		my $prior = $probe->{'battery_saver'} ? 1 : 0;
		my $set = 0;
		my $error = '';
		if (!$prior) {
			my $answer = &power_phone_battery_saver_set(1);
			$set = ($answer->{'ok'} && $answer->{'supported'}) ? 1 : 0;
			$error = $answer->{'error'} || '';
		}
		my $next = {
			screen_off_since => $since,
			active => 1,
			at => $now,
			source => $source,
			plan => 'saver',
			limit => 0,
			phone_battery_saver_before => $prior,
			phone_battery_saver_set => $set,
			phone_battery_saver_error => $error,
		};
		&power_idle_state_save($next);
		&power_phone_saver_mark(1);
		return {
			active => 1,
			applied => 'phone',
			battery_saver_before => $prior,
			battery_saver_set => $set,
			error => $error,
		};
	}
	my ($answer, $applied) = &power_apply_plan_cpu($source, 'saver', $wanted->{'limit'}, $wanted->{'boost'}, 1);
	unless ($answer->{'ok'} && (!exists $answer->{'supported'} || $answer->{'supported'})) {
		&power_idle_state_save({ screen_off_since => $since });
		return {
			active => 0,
			applied => 'cpu',
			error => $answer->{'error'} || 'the saver plan could not be applied',
			supported => $answer->{'supported'},
		};
	}
	my $next = {
		screen_off_since => $since,
		active => 1,
		at => $now,
		source => $source,
		plan => 'saver',
		limit => $wanted->{'limit'} + 0,
	};
	&power_idle_state_save($next);
	return { active => 1, applied => 'cpu', answer => $answer, last => $applied };
}

# Put the machine back to its saved plan (or Android's prior battery-saver
# state) and clear the override. reset_screen_off starts the idle clock fresh
# when a person changes the setting; skip_cpu lets a caller that is about to
# apply a new plan avoid writing the old one first.
sub power_idle_restore {
	my ($reason, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $state = &power_idle_state();
	my $was_active = $state->{'active'} ? 1 : 0;
	my $mobile = exists $opts->{'mobile'}
		? ($opts->{'mobile'} ? 1 : 0)
		: (((&subs::device_setter() || '') eq 'mobile') ? 1 : 0);
	my $battery = ref $opts->{'battery'} eq 'HASH' ? $opts->{'battery'} : undef;
	my $source = $opts->{'source'};
	my $wanted = ref $opts->{'wanted'} eq 'HASH' ? $opts->{'wanted'} : undef;
	unless (defined $source && length $source && $source eq 'ac') {
		$source = undef unless defined $source && $source eq 'battery';
	}
	if (!$source) {
		my $config = &power_config();
		unless ($battery) { $battery = &power_battery_read(); }
		$source = (!$battery->{'present'} || $battery->{'ac'}) ? 'ac' : 'battery';
		$wanted = &power_plans_for_source($config, $source) unless $wanted;
	}
	$wanted = &power_plans_for_source(&power_config(), $source) unless $wanted;
	my %result = ( ok => 1, reason => $reason, was_active => $was_active );
	if ($was_active && $mobile) {
		my $prior = $state->{'phone_battery_saver_before'} ? 1 : 0;
		if ($prior) {
			$result{'phone_battery_saver'} = { ok => 1, skipped => 'was already on', battery_saver => 1 };
		}
		elsif ($state->{'phone_battery_saver_set'}) {
			my $pct = ref $battery eq 'HASH' ? $battery->{'percentage'} : undef;
			# Never turn off the system's own low-battery saver on wake.
			if (defined $pct && $pct <= 15) {
				$result{'phone_battery_saver'} = { ok => 1, skipped => 'low battery', battery_saver => 1 };
			}
			else {
				$result{'phone_battery_saver'} = &power_phone_battery_saver_set(0);
			}
		}
		&power_phone_saver_mark(0);
	}
	elsif ($was_active && !$mobile && !$opts->{'skip_cpu'}) {
		my ($answer, $applied) = &power_apply_plan_cpu($source, $wanted->{'plan'}, $wanted->{'limit'}, $wanted->{'boost'}, 0);
		$result{'cpu'} = $answer;
		$result{'applied'} = $applied;
	}
	elsif ($mobile) {
		&power_phone_saver_mark(0);
	}
	my $keep_since = $opts->{'reset_screen_off'} ? 0 : ($state->{'screen_off_since'} || 0);
	&power_idle_state_save({ screen_off_since => $keep_since });
	return \%result;
}

# The ten-second watch's idle turn. Returns active => 1 when the temporary
# saver is in effect (the caller must not apply the saved plan over it).
sub power_idle_tick {
	my ($params) = @_;
	$params = {} unless ref $params eq 'HASH';
	my $config = ref $params->{'config'} eq 'HASH' ? $params->{'config'} : &power_config();
	my $idle_cfg = ref $config->{'idle'} eq 'HASH' ? $config->{'idle'} : { enabled => 1, minutes => 10 };
	my $mobile = defined $params->{'mobile'}
		? ($params->{'mobile'} ? 1 : 0)
		: (((&subs::device_setter() || '') eq 'mobile') ? 1 : 0);
	my $source = (defined $params->{'source'} && $params->{'source'} eq 'ac') ? 'ac' : 'battery';
	my $wanted = ref $params->{'wanted'} eq 'HASH' ? $params->{'wanted'} : &power_plans_for_source($config, $source);
	my $state = &power_idle_state();
	my $active = $state->{'active'} ? 1 : 0;
	my $now = &subs::rightNow();
	&power_phone_saver_mark(1) if $active && $mobile;
	my $probe = &power_idle_probe();
	unless (ref $probe eq 'HASH' && $probe->{'supported'}) {
		return {
			ok => 1,
			active => $active,
			skipped => $active ? 'idle saver' : 'idle probe unavailable',
			source => $source,
			plan => $active ? 'saver' : '',
			reason => ref $probe eq 'HASH' ? ($probe->{'reason'} || '') : '',
		};
	}
	if ($probe->{'media_playing'}) {
		# Audio or video playing is not idle: hold the saved plan and restart
		# the clock once playback stops.
		if ($active) {
			my $restored = &power_idle_restore('media playing', {
				source => $source,
				wanted => $wanted,
				battery => $params->{'battery'},
				mobile => $mobile,
				reset_screen_off => 1,
			});
			return { ok => 1, active => 0, skipped => 'media playing', restored => $restored, source => $source };
		}
		if (($state->{'screen_off_since'} || 0) != 0) {
			$state->{'screen_off_since'} = 0;
			&power_idle_state_save($state);
		}
		return { ok => 1, active => 0, skipped => 'media playing', source => $source };
	}
	if ($probe->{'screen_off'}) {
		my $since = $state->{'screen_off_since'} ? $state->{'screen_off_since'} + 0 : 0;
		unless ($since) {
			$since = $now;
			if (!$active) {
				$state->{'screen_off_since'} = $since;
				&power_idle_state_save($state);
			}
		}
		if ($active) {
			my $keep = $idle_cfg->{'enabled'} ? 1 : 0;
			$keep = 0 if $mobile && $source ne 'battery';
			$keep = 0 if ($wanted->{'plan'} || '') eq 'auto' || ($wanted->{'plan'} || '') eq 'saver';
			if (!$keep) {
				my $restored = &power_idle_restore('idle no longer applies', {
					source => $source,
					wanted => $wanted,
					battery => $params->{'battery'},
					mobile => $mobile,
				});
				return { ok => 1, active => 0, skipped => 'idle restored', restored => $restored, source => $source };
			}
			if ($mobile) {
				return { ok => 1, active => 1, skipped => 'idle saver', source => $source, plan => 'saver', since => $since };
			}
			my $last = ref $params->{'last'} eq 'HASH' ? $params->{'last'} : &power_last_applied();
			my $boot = &power_boot_id();
			my $still = ($last->{'ok'} && ($last->{'idle'} || 0)
				&& ($last->{'plan'} || '') eq 'saver'
				&& ($last->{'source'} || '') eq $source
				&& (($last->{'boot'} || '') eq $boot)) ? 1 : 0;
			if (!$still) {
				my $applied = &power_idle_apply_saver($config, $source, $wanted, { %{ $state || {} }, screen_off_since => $since }, $probe, 0, $params->{'battery'});
				return {
					ok => 1,
					active => $applied->{'active'} ? 1 : 0,
					skipped => $applied->{'active'} ? 'idle saver' : 'idle saver unsupported',
					source => $source,
					plan => 'saver',
					since => $since,
					apply => $applied,
				};
			}
			return { ok => 1, active => 1, skipped => 'idle saver', source => $source, plan => 'saver', since => $since };
		}
		my $minutes = $idle_cfg->{'minutes'} ? $idle_cfg->{'minutes'} + 0 : 10;
		my $eligible = $idle_cfg->{'enabled'} ? 1 : 0;
		$eligible = 0 if $mobile && $source ne 'battery';
		$eligible = 0 if ($wanted->{'plan'} || '') eq 'auto' || ($wanted->{'plan'} || '') eq 'saver';
		if ($eligible && $since && ($now - $since) >= $minutes * 60000) {
			my $applied = &power_idle_apply_saver(
				$config, $source, $wanted, { %{ $state || {} }, screen_off_since => $since },
				$probe, $mobile, $params->{'battery'}
			);
			return {
				ok => 1,
				active => $applied->{'active'} ? 1 : 0,
				skipped => $applied->{'active'} ? 'idle saver' : 'idle saver unsupported',
				source => $source,
				plan => 'saver',
				since => $since,
				apply => $applied,
			};
		}
		return { ok => 1, active => 0, skipped => 'idle waiting', source => $source, since => $since, minutes => $minutes };
	}
	# The screen is on: clear the clock and restore what the override changed.
	my $changed = 0;
	if (($state->{'screen_off_since'} || 0) != 0) {
		$state->{'screen_off_since'} = 0;
		$changed = 1;
	}
	if ($active) {
		my $restored = &power_idle_restore('screen on', {
			source => $source,
			wanted => $wanted,
			battery => $params->{'battery'},
			mobile => $mobile,
			reset_screen_off => 1,
		});
		return { ok => 1, active => 0, skipped => 'idle restored', restored => $restored, source => $source };
	}
	&power_idle_state_save($state) if $changed;
	return { ok => 1, active => 0 };
}

sub power_idle_set {
	my ($params) = @_;
	$params = {} unless ref $params eq 'HASH';
	my $config = &power_config();
	my $idle = ref $config->{'idle'} eq 'HASH' ? { %{ $config->{'idle'} } } : { enabled => 1, minutes => 10 };
	if (exists $params->{'enabled'} && defined $params->{'enabled'} && length "$params->{'enabled'}") {
		my $enabled = $params->{'enabled'};
		$idle->{'enabled'} = ($enabled =~ /^(?:1|yes|on|true)$/i) ? 1 : 0;
	}
	if (exists $params->{'minutes'} && defined $params->{'minutes'} && length "$params->{'minutes'}") {
		return { ok => 0, error => 'unknown idle timeout' }
			unless &power_timeout_valid($params->{'minutes'}, \@power_idle_minutes);
		$idle->{'minutes'} = $params->{'minutes'} + 0;
	}
	$config->{'idle'} = $idle;
	$config = &power_config_save($config);
	my $restored;
	if (!$idle->{'enabled'}) {
		$restored = &power_idle_restore('disabled', { reset_screen_off => 1 });
	}
	return { ok => 1, config => $config, restored => $restored };
}

# The daemons JawnOS stopped when it took the machine, and whether each was
# enabled before. The ledger outlives the process: an uncheck, a quit or the
# next start after a crash reads it to put the previous manager back.
sub power_takeover_state {
	my $file = $ENV{'JAWNOS_POWER_TAKEOVER_FILE'};
	if (defined $file && length $file) {
		my $text = eval { read_file($file) };
		my $stored = $text ? eval { decode_json($text) } : undef;
		return ref $stored eq 'ARRAY' ? $stored : [];
	}
	my $stored = eval { &subs::cache_get({ app => 'power', context => 'takeover' }) };
	return ref $stored eq 'ARRAY' ? $stored : [];
}

sub power_takeover_state_save {
	my ($records) = @_;
	my @clean;
	my %seen;
	for my $record (ref $records eq 'ARRAY' ? @{$records} : ()) {
		next unless ref $record eq 'HASH';
		my $unit = $record->{'unit'} // '';
		next unless $unit =~ /^[A-Za-z0-9@._-]+$/ && !$seen{$unit};
		$seen{$unit} = 1;
		push @clean, { unit => $unit, enabled => $record->{'enabled'} ? 1 : 0 };
	}
	my $file = $ENV{'JAWNOS_POWER_TAKEOVER_FILE'};
	if (defined $file && length $file) {
		eval { write_file($file, encode_json(\@clean)) };
		return \@clean;
	}
	&subs::cache_set({ app => 'power', context => 'takeover', warranty => '-1y' }, \@clean);
	return \@clean;
}

# Whether a lid switch exists. /proc/acpi/button/lid/<device>/state is the
# kernel's own answer; a machine without one has no lid and no row to show.
# A phone never has a lid, whatever its proc tree happens to expose.
sub power_lid_present {
	return 0 if (&subs::device_setter() || '') eq 'mobile';
	my $proc = $ENV{'JAWNOS_POWER_PROC'} || '/proc';
	$proc =~ s{/+$}{};
	$proc = '/' if $proc eq '';
	my @state = grep { -e } glob("$proc/acpi/button/lid/*/state");
	return @state ? 1 : 0;
}

# The sleep states this machine can enter. /sys/power/state names what the
# kernel offers; systemctl is the door we use, so a machine without it offers
# none. mem or freeze suspend; disk hibernates. Hybrid needs both.
sub power_supported_sleep_types {
	my $root = &power_sysfs_root();
	my %has = map { $_ => 1 } grep { length } split /\s+/, &power_read("$root/power/state");
	return () unless &power_command_path('systemctl');
	my @types;
	push @types, 'suspend' if $has{'mem'} || $has{'freeze'};
	push @types, 'hibernate' if $has{'disk'};
	push @types, 'hybrid_sleep' if $has{'disk'} && ($has{'mem'} || $has{'freeze'});
	push @types, 'suspend_then_hibernate' if $has{'disk'} && ($has{'mem'} || $has{'freeze'});
	return @types;
}

# The screen timer owns an X or GNOME session rather than the kernel. Report
# the method the helper will use, and never claim one when neither exists.
# A live Sway session (from the session variables or the compositor socket
# under XDG_RUNTIME_DIR). A PATH without swaymsg/swayidle is never Sway, so a
# test's fake bin keeps the X11/gsettings answer.
sub power_sway_session {
	return 1 if length($ENV{'WAYLAND_DISPLAY'} || '') && length($ENV{'SWAYSOCK'} || '');
	return 0 unless length($ENV{'WAYLAND_DISPLAY'} || '') || ($ENV{'XDG_SESSION_TYPE'} || '') eq 'wayland';
	my $runtime = $ENV{'XDG_RUNTIME_DIR'} || ('/run/user/' . $<);
	return 0 unless length $runtime && -d $runtime;
	for my $sock ( glob("$runtime/sway-ipc.*.sock") ) {
		return 1 if -S $sock;
	}
	return 0;
}

# A live JawnOS compositor session (its window socket is under
# XDG_RUNTIME_DIR, or named by JAWNOS_COMPOSITOR_SOCKET). The idle helper uses
# swayidle with jawnos-lock and jawnos-compositor-ctl there; a PATH without
# those tools is never mistaken for the compositor session.
sub power_compositor_session {
	return 0 unless &power_command_path('swayidle')
		&& &power_command_path('jawnos-lock')
		&& &power_command_path('jawnos-compositor-ctl');
	my $explicit = $ENV{'JAWNOS_COMPOSITOR_SOCKET'} || '';
	if (length $explicit) {
		return -S $explicit ? 1 : 0;
	}
	my $runtime = $ENV{'XDG_RUNTIME_DIR'} || ('/run/user/' . $<);
	return 0 unless length $runtime && -d $runtime;
	return -S "$runtime/jawnos-compositor.sock" ? 1 : 0;
}

# The screen timer owns an X or GNOME session rather than the kernel. On Sway
# the idle policy is swayidle (desktop/jawnos-idle): DPMS and the lock follow
# Power's choices through the idle.json file. On the JawnOS compositor it is
# swayidle with jawnos-lock (the padlock session lock, unlocked by a phone or
# laptop fingerprint) and jawnos-compositor-ctl for DPMS. Report the method
# the helper will use, and never claim one when neither exists.
sub power_screen_support {
	return { supported => 1, method => 'compositor' }
		if &power_command_path('swayidle')
			&& &power_command_path('jawnos-lock')
			&& &power_command_path('jawnos-compositor-ctl')
			&& &power_compositor_session();
	return { supported => 1, method => 'swayidle' }
		if &power_command_path('swayidle') && &power_command_path('swaymsg') && &power_sway_session();
	return { supported => 1, method => 'xfce' }
		if &power_command_path('xfconf-query')
			&& &power_command_path('xfce4-power-manager')
			&& (length($ENV{'DBUS_SESSION_BUS_ADDRESS'} || '') || length($ENV{'XDG_RUNTIME_DIR'} || ''))
			&& length($ENV{'HOME'} || '')
			&& -e "$ENV{'HOME'}/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml";
	return { supported => 1, method => 'gsettings' } if &power_command_path('gsettings');
	return { supported => 1, method => 'xset' } if &power_command_path('xset') && length($ENV{'DISPLAY'} || '');
	return { supported => 0, method => '', reason => 'no swayidle, jawnos-lock, gsettings or xset with a display was found' };
}

sub power_sleep_capabilities {
	my @types = &power_supported_sleep_types();
	my $mobile = (&subs::device_setter() || '') eq 'mobile';
	my $adaptive = 0;
	$adaptive = eval { &subs::adaptive_brightness_phone_supported() } ? 1 : 0 if $mobile;
	return {
		lid => (!$mobile && &power_lid_present()) ? 1 : 0,
		adaptive_brightness => $adaptive,
		types => \@types,
		screen => &power_screen_support(),
		systemd => &power_command_path('systemctl') ? 1 : 0,
	};
}

# The helper is the only writer. A direct run works on a machine whose cpufreq
# files the user owns; a refusal marked needs_sudo is retried through `sudo -n`,
# which the live image is set up to allow without a prompt.
sub power_helper {
	my (@args) = @_;
	my $script = $ENV{'JAWNOS_POWER_HELPER'} || 'scripts/jawnos_power.pl';
	return { ok => 0, error => 'the power helper is missing' } unless -e $script;
	# A scoped sudoers rule can only name an absolute path; the manager's cwd
	# is the tree root, so the relative default resolves to one.
	$script = Cwd::abs_path($script) || $script;
	my @command = ($^X, $script, @args);
	if ($ENV{'JAWNOS_POWER_DRY_RUN'}) {
		return { ok => 1, dry_run => 1, command => \@command };
	}
	my $answer = &power_helper_run(\@command);
	if (ref $answer eq 'HASH' && !$answer->{'ok'}
		&& (($answer->{'error'} || '') eq 'permission' || $answer->{'needs_sudo'})) {
		my $sudo = &power_command_path('sudo');
		if ($sudo) {
			my $retry = &power_helper_run([$sudo, '-n', @command]);
			$retry->{'sudo'} = 1 if ref $retry eq 'HASH';
			return $retry if ref $retry eq 'HASH';
		}
	}
	return $answer;
}

sub power_helper_run {
	my ($command) = @_;
	my $run = eval {
		&subs::subprocessor_command($command, {
			name => 'power helper',
			stdout => 'capture',
			stderr => 'inherit',
			warranty => '20s',
		});
	};
	return { ok => 0, error => 'the power helper could not start' } unless ref $run eq 'HASH' && $run->{'pid'};
	my $answer = eval { decode_json($run->{'output'} // '') };
	return $answer if ref $answer eq 'HASH';
	return { ok => 0, error => 'the power helper did not return a readable answer' };
}

sub power_plans_for_source {
	my ($config, $source) = @_;
	my $entry = $config->{$source} || {};
	return {
		plan => &power_plan_valid($entry->{'plan'}) ? $entry->{'plan'} : 'balanced',
		limit => &power_limit_round($entry->{'limit'}),
		boost => $entry->{'boost'} ? 1 : 0,
	};
}

sub power_apply_plan {
	my ($source, $plan, $limit, $boost) = @_;
	$source = 'battery' unless defined $source && $source eq 'ac';
	$plan = 'saver' if defined $plan && lc($plan) eq 'powersaver';
	$plan = 'auto' unless &power_plan_valid($plan);
	$limit = &power_limit_round($limit);
	$boost = &power_plans_for_source(&power_config(), $source)->{'boost'} unless defined $boost;
	$boost = $boost ? 1 : 0;
	my $answer;
	my @policy = &power_cpu_policies();
	my $writable = scalar grep { -w "$_/scaling_governor" } @policy;
	my $mobile = (&subs::device_setter() || '') eq 'mobile';
	if ($mobile && !$writable) {
		my $phone = eval {
			my $block = &power_sleep_block(&power_config(), $plan);
			&subs::phone_profile_apply($plan, $block->{'adaptive_brightness'});
		};
		if (ref $phone eq 'HASH' && $phone->{'ok'} && $phone->{'supported'}) {
			my $state = {
				at => &subs::rightNow(),
				source => $source,
				plan => $plan,
				limit => $limit,
				boost => $boost,
				boot => &power_boot_id(),
				ok => 1,
				error => '',
				supported => 1,
			};
			&power_last_applied_save($state);
			return { ok => 1, supported => 1, bridge => 1, plan => $plan, limit => $limit,
				source => $source, phone => $phone };
		}
		# Android exposes no public CPU-governor API and the phone's profile
		# bridge is silent or ungranted: told the truth instead of being sent a
		# call nothing answers. ok=1 records the decision so the tick stops
		# retrying it; supported=0 tells the app.
		$answer = { ok => 1, supported => 0, error => '', bridge => 1, plan => $plan, limit => $limit,
			reason => 'Android does not expose the CPU plan' };
		my $state = {
			at => &subs::rightNow(),
			source => $source,
			plan => $plan,
			limit => $limit,
			boost => $boost,
			boot => &power_boot_id(),
			ok => 1,
			error => '',
			supported => 0,
		};
		&power_last_applied_save($state);
		return { %{$answer}, source => $source, plan => $plan, limit => $limit };
	}
	$answer = &power_helper('apply', $plan, $limit);
	my $state = {
		at => &subs::rightNow(),
		source => $source,
		plan => $plan,
		limit => $limit,
		boost => $boost,
		boot => &power_boot_id(),
		ok => $answer->{'ok'} ? 1 : 0,
		error => $answer->{'error'} || '',
		supported => exists $answer->{'supported'} ? ($answer->{'supported'} ? 1 : 0) : 1,
	};
	&power_last_applied_save($state);
	my %result = (%{$answer}, source => $source, plan => $plan, limit => $limit);
	# A real plan also switches that profile's timers and lid rule, and stops
	# the competing daemon. Auto leaves both alone: auto means the machine (or
	# auto-cpufreq) keeps its own schedule, so there is nothing to race. A
	# failed sleep write never changes the plan's own verdict.
	my $config = &power_config();
	if ($plan ne 'auto') {
		my ($sleep_answer, $ignored) = &power_sleep_write(
			&power_sleep_block($config, $plan),
			undef,
			1,
		);
		$result{'sleep'} = { %{$sleep_answer}, plan => $plan, sleep_ignored => $ignored };
		$result{'takeover'} = &power_takeover();
	}
	else {
		# Auto leaves the lid and the suspend depth to the machine, exactly as it
		# leaves the CPU and the competing daemons alone.
		$result{'sleep'} = &power_sleep_release();
	}
	# The power limit and the ceiling belong to the machine, not to a plan, and
	# the master switch is already on for every caller - so Auto restores them too.
	$result{'boost'} = &power_boost_apply($boost);
	$result{'charge'} = &power_charge_apply($config);
	# The plan has just written its own ceiling; the guard re-caps it on its next
	# ten-second turn rather than leaving a stale cap in its note.
	&power_thermal_state_save({});
	return \%result;
}

# Save one source's plan and speed limit. `live` resolves to the source the
# machine is on now, so a panel built from a reading a minute old cannot edit
# the source the cable has already left. A caller may name only one of the two
# (the taskbar panel sets the plan and the limit with separate presses); the
# other is kept as that source has it.
sub power_plan_set {
	my ($source, $plan, $limit, $boost) = @_;
	# The old capability description called the saver plan "powersaver"; accept
	# that spelling at the door and store the canonical id.
	$plan = 'saver' if defined $plan && lc($plan) eq 'powersaver';
	if (!defined $source || !length $source || $source eq 'live') {
		my $battery = &power_battery_read();
		$source = (!$battery->{'present'} || $battery->{'ac'}) ? 'ac' : 'battery';
	}
	return { ok => 0, error => 'unknown source' } unless $source eq 'ac' || $source eq 'battery';
	my $config = &power_config();
	my $entry = ref $config->{$source} eq 'HASH' ? $config->{$source} : {};
	$plan = &power_plan_valid($entry->{'plan'}) ? $entry->{'plan'} : 'balanced'
		unless defined $plan && length $plan;
	return { ok => 0, error => 'unknown plan' } unless &power_plan_valid($plan);
	$limit = $entry->{'limit'} unless defined $limit && length $limit;
	$limit = &power_limit_round($limit);
	my $keep_boost = $entry->{'boost'} ? 1 : 0;
	$keep_boost = ($boost ? 1 : 0) if defined $boost && length $boost;
	$config->{$source} = { plan => $plan, limit => $limit, boost => $keep_boost };
	$config = &power_config_save($config);
	my $status = &power_status();
	my $applied;
	# Saving a plan is not a way to take the machine back from the system: when
	# the master switch is off the plan is only stored, and the tick leaves the
	# kernel alone.
	if ($config->{'manage'} && ($status->{'source'} || '') eq $source) {
		&power_idle_restore('plan changed', {
			skip_cpu => 1,
			reset_screen_off => 1,
			source => $source,
		});
		$applied = &power_apply_plan($source, $plan, $limit);
	}
	return { ok => 1, config => $config, applied => $applied };
}

sub power_auto_set {
	my ($on) = @_;
	my $config = &power_config();
	$config->{'auto'} = $on ? 1 : 0;
	$config = &power_config_save($config);
	return { ok => 1, config => $config };
}

# The low-battery guard's switch. It is stored even on a phone (where the
# toggle is not drawn) or a desktop with no pack, so a setting carried to
# another machine is not lost; the guard itself only runs on a computer or a
# controller with a battery.
sub power_guard_set {
	my ($on, $warn, $shutdown) = @_;
	my $config = &power_config();
	my $guard = ref $config->{'guard'} eq 'HASH'
		? { %{ $config->{'guard'} } }
		: { enabled => 1, warn => 10, shutdown => 5 };
	$guard->{'enabled'} = $on ? 1 : 0 if defined $on;
	$guard->{'warn'} = &power_guard_percent($warn, $guard->{'warn'} || 10) if defined $warn;
	$guard->{'shutdown'} = &power_guard_percent($shutdown, $guard->{'shutdown'} || 5) if defined $shutdown;
	$guard->{'shutdown'} = $guard->{'warn'} - 1 if $guard->{'shutdown'} >= $guard->{'warn'};
	$config->{'guard'} = $guard;
	$config = &power_config_save($config);
	return { ok => 1, config => $config };
}

# The checkbox beside the management line: JawnOS writes the power knobs, or
# the system keeps them. Turning it on applies the saved plan now; turning it
# off stops every automatic write, including the boot restore, and puts back the
# daemons the takeover recorded.
sub power_manage_set {
	my ($on) = @_;
	my $idle_restored;
	if (!$on) {
		# Put the saved plan back before handing the machine to the system.
		$idle_restored = &power_idle_restore('system managed');
	}
	my $config = &power_config();
	$config->{'manage'} = $on ? 1 : 0;
	$config = &power_config_save($config);
	my $applied;
	my $release;
	if ($config->{'manage'}) {
		$applied = &power_apply_current();
	}
	else {
		$release = &power_release_takeover();
		$config = &power_config();
	}
	my $thermal = $config->{'manage'} ? undef : &power_thermal_release();
	return { ok => 1, config => $config, applied => $applied, release => $release, thermal => $thermal, idle => $idle_restored };
}

sub power_apply_current {
	my $status = &power_status();
	my $source = ($status->{'source'} || '') eq 'ac' ? 'ac' : 'battery';
	my $wanted = &power_plans_for_source(&power_config(), $source);
	&power_idle_restore('apply now', {
		skip_cpu => 1,
		reset_screen_off => 1,
		source => $source,
		wanted => $wanted,
	});
	return &power_apply_plan($source, $wanted->{'plan'}, $wanted->{'limit'});
}

# The sleep rules a plan runs with: its own block when the person changed it,
# otherwise the top-level block every plan falls back to.
sub power_sleep_block {
	my ($config, $plan) = @_;
	$config = &power_config() unless ref $config eq 'HASH';
	my $profiles = ref $config->{'profiles'} eq 'HASH' ? $config->{'profiles'} : {};
	my $block = $profiles->{$plan};
	$block = $config->{'sleep'} unless ref $block eq 'HASH';
	return { %{ $block || {} } };
}

# One write through the helper, shared by the global block and a profile block.
# A machine with no sleep state cannot honour a sleep timer; write 0 instead of
# asking logind to enter a state this kernel does not offer. A controller never
# writes one either: its Leave menu does not offer Sleep (a system suspend would
# take the radios down), and logind's own idle action must not become the timer
# the menu refuses. That also defuses a nonzero value left in an older row.
# `own` is set when JawnOS is the lid owner: the helper then bypasses the
# desktop's lid inhibitor, yields the desktop's own lid action, and asks the
# kernel for deep S3. A controller or a machine with no lid never owns one.
sub power_sleep_write {
	my ($block, $capabilities, $own) = @_;
	$capabilities = &power_sleep_capabilities() unless ref $capabilities eq 'HASH';
	my $types = ref $capabilities->{'types'} eq 'ARRAY' ? $capabilities->{'types'} : [];
	my $requested = $block->{'sleep_timeout'} // 0;
	my $controller = (&subs::device_setter() || '') eq 'controller';
	my $effective_sleep = (!$controller && @{$types}) ? $requested : 0;
	my $own_effective = ($own && !$controller && @{$types}) ? 1 : 0;
	my $answer = &power_helper(
		'settings',
		$block->{'screen_timeout'},
		$effective_sleep,
		$block->{'lid_action'},
		$block->{'sleep_type'},
		$own_effective,
		$block->{'power_action'} // 'poweroff',
		$block->{'suspend_depth'} // 'shallow',
	);
	return ($answer, $effective_sleep == $requested ? 0 : 1);
}

# Save the sleep and display block. Every supplied value is checked before it
# is stored, and a sleep state the machine cannot enter is refused rather than
# saved and reported as applied. With a plan, the block belongs to that profile
# and is written to the machine only when that plan is the one in effect.
sub power_sleep_set {
	my ($params) = @_;
	$params = {} unless ref $params eq 'HASH';
	my $config = &power_config();
	my $plan = defined $params->{'plan'} ? $params->{'plan'} : '';
	my $per_plan = &power_plan_valid($plan);
	my $sleep = $per_plan ? &power_sleep_block($config, $plan) : { %{ $config->{'sleep'} } };
	if (exists $params->{'screen_timeout'}) {
		return { ok => 0, error => 'unknown screen timeout' }
			unless &power_timeout_valid($params->{'screen_timeout'}, \@power_screen_timeouts);
		$sleep->{'screen_timeout'} = $params->{'screen_timeout'} + 0;
	}
	if (exists $params->{'sleep_timeout'}) {
		return { ok => 0, error => 'unknown sleep timeout' }
			unless &power_timeout_valid($params->{'sleep_timeout'}, \@power_sleep_timeouts);
		$sleep->{'sleep_timeout'} = $params->{'sleep_timeout'} + 0;
	}
	if (exists $params->{'lid_action'}) {
		return { ok => 0, error => 'unknown lid action' } unless &power_lid_action_valid($params->{'lid_action'});
		$sleep->{'lid_action'} = $params->{'lid_action'};
	}
	if (exists $params->{'power_action'}) {
		return { ok => 0, error => 'unknown power button action' }
			unless &power_power_action_valid($params->{'power_action'});
		$sleep->{'power_action'} = $params->{'power_action'};
	}
	my $capabilities = &power_sleep_capabilities();
	if (exists $params->{'suspend_depth'}) {
		return { ok => 0, error => 'unknown suspend depth' }
			unless &power_suspend_depth_valid($params->{'suspend_depth'});
		$sleep->{'suspend_depth'} = $params->{'suspend_depth'};
	}
	if (exists $params->{'adaptive_brightness'}) {
		return { ok => 0, error => 'unknown adaptive brightness' }
			unless &power_adaptive_brightness_valid($params->{'adaptive_brightness'});
		$sleep->{'adaptive_brightness'} = $params->{'adaptive_brightness'};
	}
	if (exists $params->{'sleep_type'}) {
		my $type = $params->{'sleep_type'};
		return { ok => 0, error => 'unknown sleep type' } unless &power_sleep_type_valid($type);
		return { ok => 0, supported => 0, error => 'this machine cannot ' . $type, capabilities => $capabilities }
			unless grep { $_ eq $type } @{$capabilities->{'types'}};
		$sleep->{'sleep_type'} = $type;
	}
	if ($per_plan) {
		$config->{'profiles'}{$plan} = $sleep;
	}
	else {
		$config->{'sleep'} = $sleep;
	}
	$config = &power_config_save($config);
	# A profile that is not the one the machine is on is only stored: its timers
	# take effect when the plan does.
	my $in_effect = 1;
	if ($per_plan) {
		my $source = (&power_status()->{'source'} || '') eq 'ac' ? 'ac' : 'battery';
		$in_effect = (($config->{$source}{'plan'} || '') eq $plan) ? 1 : 0;
	}
	return {
		ok => 1,
		config => $config,
		capabilities => $capabilities,
		applied => undef,
		sleep_ignored => 0,
	} unless $in_effect;
	my $last = &power_last_applied();
	my $current_plan = $per_plan
		? $plan
		: (&power_plan_valid($last->{'plan'}) ? $last->{'plan'} : 'balanced');
	my $own = ($config->{'manage'} && $current_plan ne 'auto') ? 1 : 0;
	my ($answer, $ignored) = &power_sleep_write($sleep, $capabilities, $own);
	my $mobile = (&subs::device_setter() || '') eq 'mobile';
	my $adaptive_answer;
	if ($mobile && exists $params->{'adaptive_brightness'}) {
		$adaptive_answer = eval { &subs::adaptive_brightness_phone_set($sleep->{'adaptive_brightness'} eq 'yes') };
	}
	return {
		%{$answer},
		ok => $answer->{'ok'} ? 1 : 0,
		config => $config,
		applied => $answer,
		capabilities => $capabilities,
		sleep_ignored => $ignored,
		(exists $params->{'adaptive_brightness'} ? (adaptive_brightness => $adaptive_answer) : ()),
	};
}

# Put the lid and the suspend depth back in the desktop's and the kernel's
# hands. Management off and an Auto plan both use it; the write is idempotent.
sub power_sleep_release {
	my $config = &power_config();
	my $last = &power_last_applied();
	my $source = (($last->{'source'} || '') eq 'battery') ? 'battery' : 'ac';
	my $plan = &power_plans_for_source($config, $source)->{'plan'};
	my ($answer, $ignored) = &power_sleep_write(&power_sleep_block($config, $plan), undef, 0);
	return { %{$answer}, sleep_ignored => $ignored };
}

sub power_sleep_now {
	my ($type) = @_;
	$type = 'suspend' unless defined $type && length $type;
	return { ok => 0, error => 'unknown sleep type' } unless &power_sleep_type_valid($type);
	my $capabilities = &power_sleep_capabilities();
	return { ok => 0, supported => 0, error => 'this machine cannot ' . $type, capabilities => $capabilities }
		unless grep { $_ eq $type } @{$capabilities->{'types'}};
	return { %{ &power_helper('sleep', $type) }, type => $type };
}

# A computer or a controller has no guaranteed low-battery action, and a
# handheld's rk818 protection is a hard rail cut: the screen goes dark and the
# board needs the charger before it will start. Warn once at the configured
# warning (ten percent by default), then ask for a clean poweroff at the
# configured shutdown (five by default) after a second ten-second tick confirms
# the reading. The Power page's switch turns this off and moves both
# percentages; a phone keeps Android's own handling and is skipped.
sub power_battery_guard {
	my ($battery, $config) = @_;
	$config = &power_config() unless ref $config eq 'HASH';
	my $guard_on = ref $config->{'guard'} eq 'HASH' ? $config->{'guard'}{'enabled'} : 1;
	return { ok => 1, skipped => 'guard off' } unless $guard_on;
	my $machine = &subs::device_setter() || '';
	return { ok => 1, skipped => 'not a battery machine' }
		unless $machine eq 'controller' || $machine eq 'computer';
	$battery = &power_battery_read() unless ref $battery eq 'HASH';
	return { ok => 1, skipped => 'no battery' } unless $battery->{'present'};
	return { ok => 1, skipped => 'on mains' } if $battery->{'ac'};
	my $percentage = $battery->{'percentage'};
	return { ok => 1, skipped => 'no reading' } unless defined $percentage;
	my $guard = ref $config->{'guard'} eq 'HASH' ? $config->{'guard'} : {};
	my $warn_at = &power_guard_percent($guard->{'warn'}, 10);
	my $shutdown_at = &power_guard_percent($guard->{'shutdown'}, 5);
	$shutdown_at = $warn_at - 1 if $shutdown_at >= $warn_at;

	my $boot = &power_boot_id();
	my $state = eval { &subs::cache_get({ app => 'power', context => 'battery_guard' }) };
	$state = {} unless ref $state eq 'HASH';
	$state = {} if length $boot && (($state->{'boot'} // '') ne $boot);
	$state->{'boot'} = $boot if length $boot;
	my $now = time;
	my $changed = 0;
	my $warned = $state->{'warned'} ? 1 : 0;
	my $low_at = $state->{'low_at'} || 0;
	my $shutdown = $state->{'shutdown'} ? 1 : 0;

	if (!$warned && $percentage <= $warn_at) {
		eval {
			&subs::notification_sender({
				app => 'power', role => 'citizen', title => 'Battery low',
				message => "The battery has about $percentage% left. Plug it in.",
				image => '/images/decipherable/information.png', urgent => 1,
			});
		};
		$warned = 1; $changed = 1;
	}

	if (!$shutdown && $percentage <= $shutdown_at) {
		if (!$low_at) { $low_at = $now; $changed = 1; }
		elsif ($now - $low_at >= 10) {
			my $answer = eval { &subs::power_action('shutdown') };
			my $ok = ref $answer eq 'HASH' && $answer->{'ok'} ? 1 : 0;
			$shutdown = 1; $changed = 1;
			$state->{'shutdown_ok'} = $ok;
			eval {
				&subs::notification_sender({
					app => 'power', role => 'citizen', title => 'Battery almost empty',
					message => $ok
						? 'The machine is shutting down to protect the battery.'
						: 'The machine could not shut down. Plug it in now.',
					image => '/images/decipherable/information.png', urgent => 1, silent => $ok ? 1 : 0,
				});
			};
		}
	}
	elsif ($percentage > $shutdown_at && $low_at) { $low_at = 0; $changed = 1; }

	if ($changed) {
		$state->{'warned'} = $warned;
		$state->{'low_at'} = $low_at;
		$state->{'shutdown'} = $shutdown;
		$state->{'percentage'} = $percentage + 0;
		$state->{'at'} = $now;
		eval { &subs::cache_set({ app => 'power', context => 'battery_guard', warranty => '-30d' }, $state); };
	}
	return { ok => 1, percentage => $percentage + 0, warned => $warned, shutdown => $shutdown };
}

# The slow loop's turn: when the cable changes, the plan saved for that source
# is applied once. The saved "last applied" row is what makes this idempotent -
# every poll after the first is a no-op, so the ten-second tick cannot rewrite
# sysfs forever.
#
# That row survives a reboot, but the kernel's own governor does not, so a row
# from an earlier boot is not evidence that the machine still holds the plan.
# When the boot id changes, take the saved plan back once even with automatic
# switching off: a reboot is not a plan switch. The same-boot dedupe below still
# keeps the ten-second tick from rewriting sysfs.
#
# The takeover is a plain stop, so a daemon can return without a cable change.
# A real plan is re-applied when a competing daemon is running again, which both
# stops it and restores the CPU it may have changed; Auto still leaves it alone.
# The probe costs a helper run, so it rides a minute clock while the battery is
# read every ten seconds.
sub power_plan_tick {
	my $config = &power_config();
	my $machine = &subs::device_setter() || '';
	my $guarded = $machine eq 'controller' || $machine eq 'computer';
	my $battery = $guarded ? &power_battery_read() : undef;
	my $guard = &power_battery_guard($battery, $config);
	return { ok => 1, skipped => 'system managed', guard => $guard } unless $config->{'manage'};
	# The ceiling is a choice the kernel does not remember either. Put it back
	# when a boot, the firmware or a restored daemon has moved it.
	&power_charge_apply($config);
	$battery = &power_battery_read() unless ref $battery eq 'HASH';
	return { ok => 1, skipped => 'no battery', guard => $guard } unless $battery->{'present'};
	my $source = $battery->{'ac'} ? 'ac' : 'battery';
	my $wanted = &power_plans_for_source($config, $source);
	my $last = &power_last_applied();
	my $boot = &power_boot_id();
	my $idle = &power_idle_tick({
		config => $config,
		source => $source,
		wanted => $wanted,
		last => $last,
		battery => $battery,
		mobile => ($machine eq 'mobile'),
	});
	if ($idle->{'active'}) {
		return {
			ok => 1,
			skipped => 'idle saver',
			idle => $idle,
			source => $source,
			plan => 'saver',
			limit => $wanted->{'limit'},
		};
	}
	$last = &power_last_applied() if $idle->{'restored'};
	if (length $boot && (($last->{'boot'} // '') ne $boot)) {
		$power_start_applied = 1;
		return &power_apply_plan($source, $wanted->{'plan'}, $wanted->{'limit'});
	}
	# A restart is not a boot, and the saved row still matches, so the dedupe
	# below would skip the first apply. The lid ownership and the deep-suspend
	# write are not in that row, so take the plan once after each process start.
	if (!$power_start_applied) {
		$power_start_applied = 1;
		return &power_apply_plan($source, $wanted->{'plan'}, $wanted->{'limit'});
	}
	if (!defined $power_manager_probed_at || time - $power_manager_probed_at >= 60) {
		$power_manager_probed_at = time;
		my $manager = &power_manager();
		my $active = ref $manager eq 'HASH' && ref $manager->{'units'} eq 'ARRAY' ? $manager->{'units'} : [];
		if (@{$active} && $wanted->{'plan'} ne 'auto') {
			$power_start_applied = 1;
			return &power_apply_plan($source, $wanted->{'plan'}, $wanted->{'limit'});
		}
	}
	return { ok => 1, skipped => 'auto is off' } unless $config->{'auto'};
	return { ok => 1, skipped => 'already applied' }
		if $last->{'ok'} && ($last->{'source'} || '') eq $source
			&& ($last->{'plan'} || '') eq $wanted->{'plan'}
			&& ($last->{'limit'} || 0) == $wanted->{'limit'}
			&& ($last->{'boost'} || 0) == $wanted->{'boost'};
	return &power_apply_plan($source, $wanted->{'plan'}, $wanted->{'limit'});
}

# The thermal guard. The package temperature above a target caps the CPU's
# speed ceiling; the cap falls five points per degree over the target, never
# below the floor, and is dropped once the machine cools three degrees below the
# target. The plan owns the ceiling; the guard only narrows it, and every write
# goes through the same `limit` helper command the plan uses.
sub power_thermal_state {
	my $state = eval { &subs::cache_get({ app => 'power', context => 'thermal' }) };
	return ref $state eq 'HASH' ? $state : {};
}

sub power_thermal_state_save {
	my ($state) = @_;
	eval { &subs::cache_set({ app => 'power', context => 'thermal', warranty => '-1d' }, $state) };
	return $state;
}

sub power_thermal_release {
	my ($reason) = @_;
	my $state = &power_thermal_state();
	my $last = defined $state->{'effective'} ? $state->{'effective'} + 0 : undef;
	my $plan = defined $state->{'plan_limit'} ? $state->{'plan_limit'} + 0 : undef;
	return { ok => 1, skipped => $reason || 'not active' } unless defined $last;
	my $answer;
	if (defined $plan && $last != $plan) {
		$answer = &power_helper('limit', $plan);
	}
	&power_thermal_state_save({});
	return {
		ok => 1,
		skipped => $reason || 'released',
		released => (defined $answer && ref $answer eq 'HASH' && $answer->{'ok'}) ? 1 : 0,
		answer => $answer,
	};
}

sub power_thermal_tick {
	my $config = &power_config();
	my $thermal = ref $config->{'thermal'} eq 'HASH' ? $config->{'thermal'} : {};
	return &power_thermal_release('system managed') unless $config->{'manage'};
	return &power_thermal_release('guard off') unless $thermal->{'enabled'};
	my $battery = &power_battery_read();
	my $source = (!$battery->{'present'} || $battery->{'ac'}) ? 'ac' : 'battery';
	my $wanted = &power_plans_for_source($config, $source);
	return &power_thermal_release('auto plan') if ($wanted->{'plan'} || '') eq 'auto';
	my $cpu = &power_cpu_read();
	my $temp = $cpu->{'temp_c'};
	return { ok => 1, skipped => 'no temperature' } unless defined $temp;
	my $target = &power_thermal_target_valid($thermal->{'target_c'}) ? $thermal->{'target_c'} + 0 : 90;
	my $floor = &power_thermal_floor_valid($thermal->{'floor_pct'}) ? $thermal->{'floor_pct'} + 0 : 50;
	my $hysteresis = 3;
	my $state = &power_thermal_state();
	my $active = $state->{'active'} ? 1 : 0;
	$active = 1 if !$active && $temp >= $target;
	$active = 0 if $active && $temp <= $target - $hysteresis;
	my $cap = 100;
	if ($active) {
		my $over = $temp - $target;
		$over = 0 if $over < 0;
		$cap = 100 - $over * 5;
		$cap = $floor if $cap < $floor;
	}
	my $plan_limit = &power_limit_round($wanted->{'limit'});
	my $effective = &power_limit_round($plan_limit * $cap / 100);
	$effective = $floor if $effective < $floor;
	$effective = $plan_limit if $effective > $plan_limit;
	my $last = defined $state->{'effective'} ? $state->{'effective'} + 0 : undef;
	my $answer;
	if (!defined $last || $last != $effective || ($state->{'plan_limit'} // -1) != $plan_limit) {
		$answer = &power_helper('limit', $effective);
	}
	my $ok = $answer ? ((ref $answer eq 'HASH' && $answer->{'ok'}) ? 1 : 0) : 1;
	&power_thermal_state_save({
		active => $active,
		cap => $cap,
		effective => $effective,
		plan_limit => $plan_limit,
		temp_c => $temp + 0,
		source => $source,
		at => &subs::rightNow(),
		ok => $ok,
	});
	return {
		ok => $ok,
		active => $active,
		temp_c => $temp + 0,
		target_c => $target,
		floor_pct => $floor,
		cap => $cap,
		effective_limit => $effective,
		plan_limit => $plan_limit,
		($answer ? (
			applied => (ref $answer eq 'HASH' && $answer->{'ok'} && !$answer->{'dry_run'}) ? 1 : 0,
			error => (ref $answer eq 'HASH' ? ($answer->{'error'} || '') : 'the limit helper failed'),
		) : ()),
	};
}

sub power_thermal_set {
	my ($params) = @_;
	$params = {} unless ref $params eq 'HASH';
	my $config = &power_config();
	my $thermal = ref $config->{'thermal'} eq 'HASH' ? { %{ $config->{'thermal'} } } : {};
	$thermal->{'enabled'} = $params->{'enabled'} ? 1 : 0 if exists $params->{'enabled'};
	if (exists $params->{'target_c'}) {
		return { ok => 0, error => 'unknown target temperature' }
			unless &power_thermal_target_valid($params->{'target_c'});
		$thermal->{'target_c'} = $params->{'target_c'} + 0;
	}
	if (exists $params->{'floor_pct'}) {
		return { ok => 0, error => 'unknown floor' }
			unless &power_thermal_floor_valid($params->{'floor_pct'});
		$thermal->{'floor_pct'} = $params->{'floor_pct'} + 0;
	}
	$config->{'thermal'} = $thermal;
	$config = &power_config_save($config);
	return { ok => 1, config => $config, applied => &power_thermal_tick() };
}

sub power_boost_watts_set {
	my ($watts) = @_;
	return { ok => 0, error => 'the ceiling must be 0 to 100 watts' }
		unless &power_boost_watts_valid($watts);
	$watts += 0;
	my $config = &power_config();
	$config->{'boost_watts'} = $watts;
	$config = &power_config_save($config);
	my $applied;
	if ($config->{'manage'}) {
		my $status = &power_status();
		my $source = ($status->{'source'} || '') eq 'ac' ? 'ac' : 'battery';
		my $wanted = &power_plans_for_source($config, $source);
		$applied = &power_boost_apply($wanted->{'boost'}) if ($wanted->{'plan'} || '') ne 'auto';
	}
	return { ok => 1, config => $config, applied => $applied };
}

# The package power limit: the switch's write. The helper records the boot pair
# of every RAPL package domain in /run and restores it when the switch is off;
# a machine without intel-rapl is told by its reading and left alone.
sub power_boost_apply {
	my ($on) = @_;
	$on = $on ? 1 : 0;
	my $cpu = &power_cpu_read();
	return { ok => 1, applied => 0, supported => 0 } unless $cpu->{'power_limit_supported'};
	my $config = &power_config();
	my $watts = defined $config->{'boost_watts'} ? $config->{'boost_watts'} + 0 : 0;
	my $answer = &power_helper('boost', $on, $watts);
	return {
		%{ ref $answer eq 'HASH' ? $answer : { ok => 0, error => 'the boost helper failed' } },
		applied => (ref $answer eq 'HASH' && $answer->{'ok'} && !$answer->{'dry_run'}) ? 1 : 0,
		on => $on,
	};
}

# UPower's hwdb/udev charge tuple. Some kernels expose only the end threshold
# while the model hwdb still carries a start,end pair; UPower reports that pair
# even when the writable sysfs end attribute disagrees. This is read-only: the
# helper writes only charge_control_end_threshold, and a hwdb tuple is not a
# saved JawnOS ceiling.
sub power_charge_reported_read {
	my ($battery, $root) = @_;
	return unless defined $battery && length $battery;
	my $name = $battery;
	$name =~ s{.*/}{};
	my $data_dir = (defined $root && $root ne '/sys') ? "$root/run/udev/data" : '/run/udev/data';
	my $path = "$data_dir/+power_supply:$name";
	return unless -f $path && -r _;
	open my $fh, '<', $path or return;
	my $limit;
	while (my $line = <$fh>) {
		if ($line =~ /^(?:E:)?CHARGE_LIMIT=(.+?)\s*$/) {
			$limit = $1;
			last;
		}
	}
	close $fh;
	return unless defined $limit && length $limit;

	my ($start, $end) = split /,/, $limit, 2;
	$start = undef if !defined $start || $start eq '_' || $start !~ /^\d+$/;
	$start += 0 if defined $start;
	$end = undef if !defined $end || $end eq '_' || $end !~ /^\d+$/;
	$end += 0 if defined $end;

	my %reported = (source => 'udev', raw => $limit);
	$reported{'start'} = $start if defined $start;
	$reported{'end'} = $end if defined $end;
	return \%reported;
}

# The laptop battery's own charge ceiling. Not every pack exposes one, so a
# machine without charge_control_end_threshold reports unsupported rather than
# offering a control that writes nowhere.
sub power_charge_read {
	my $root = &power_sysfs_root();
	my @supply = grep { -d } glob("$root/class/power_supply/*");
	my ($battery) = grep {
		my $type = lc(&power_read("$_/type"));
		$type eq 'battery' || -e "$_/capacity";
	} @supply;
	return { supported => 0 } unless $battery;
	my $path = "$battery/charge_control_end_threshold";
	return { supported => 0 } unless -e $path;
	my $end = &power_number($path);
	return { supported => 0 } unless defined $end;

	my $result = { supported => 1, end => $end, min => 50, max => 100, path => $path };
	my $start_path = "$battery/charge_control_start_threshold";
	if (-e $start_path) {
		my $start = &power_number($start_path);
		$result->{'start'} = $start if defined $start;
	}

	my $reported = &power_charge_reported_read($battery, $root);
	if ($reported) {
		$result->{'reported_source'} = 'udev';
		$result->{'reported_raw'} = $reported->{'raw'} if defined $reported->{'raw'};
		$result->{'reported_start'} = $reported->{'start'} if defined $reported->{'start'};
		$result->{'reported_end'} = $reported->{'end'} if defined $reported->{'end'};
		if (defined $reported->{'end'} && $reported->{'end'} != $end) {
			$result->{'reported_end_mismatch'} = 1;
		}
		if (defined $reported->{'start'} && !defined $result->{'start'}) {
			$result->{'start_reported_only'} = 1;
		}
	}
	return $result;
}

sub power_charge_set {
	my ($end) = @_;
	return { ok => 0, error => 'the charge limit must be between 50 and 100' }
		unless &power_charge_valid($end);
	$end += 0;
	my $answer = &power_helper('charge', $end);
	my $result = { %{ ref $answer eq 'HASH' ? $answer : { ok => 0, error => 'the charge helper failed' } }, charge => &power_charge_read() };
	# The kernel has no memory for this choice: the firmware or a competing
	# daemon returns the pack to 100%. Store it only once the write landed, so a
	# saved value always means the pack took it at least once.
	if (ref $answer eq 'HASH' && $answer->{'ok'} && !$answer->{'dry_run'}) {
		my $config = &power_config();
		$config->{'charge'} = { end => $end };
		$config = &power_config_save($config);
		$result->{'end'} = $end;
		$result->{'config'} = $config;
	}
	return $result;
}

# The ceiling the person chose, or 0 when there is none.
sub power_charge_saved {
	my ($config) = @_;
	$config = &power_config() unless ref $config eq 'HASH';
	my $entry = ref $config->{'charge'} eq 'HASH' ? $config->{'charge'} : {};
	my $end = $entry->{'end'};
	return &power_charge_valid($end) ? $end + 0 : 0;
}

# Put the saved ceiling back after a boot, a firmware reset or a daemon that
# rewrote it. A pack already at the chosen value costs one read and no write;
# a machine without the attribute is left alone rather than retried forever.
sub power_charge_apply {
	my ($config) = @_;
	my $end = &power_charge_saved($config);
	return { ok => 1, applied => 0 } unless $end;
	my $charge = &power_charge_read();
	return { ok => 1, applied => 0, supported => 0 } unless $charge->{'supported'};
	return { ok => 1, applied => 0, end => $end }
		if defined $charge->{'end'} && $charge->{'end'} == $end;
	my $answer = &power_helper('charge', $end);
	return {
		%{ ref $answer eq 'HASH' ? $answer : { ok => 0, error => 'the charge helper failed' } },
		applied => (ref $answer eq 'HASH' && $answer->{'ok'}) ? 1 : 0,
		end => $end,
	};
}

# Once JawnOS writes the CPU and the sleep rules, a second daemon re-applying
# its own profile is two writers racing, so a real plan stops
# power-profiles-daemon, tlp and auto-cpufreq. Plan auto leaves them alone:
# auto means they stay in charge. Each daemon that was stopped is written to a
# ledger with the enabled state it had, so releasing or restarting can put it
# back exactly as it was.
sub power_takeover {
	my $answer = &power_helper('takeover');
	my $records = ref $answer eq 'HASH' && ref $answer->{'records'} eq 'ARRAY' ? $answer->{'records'} : [];
	if (@{$records}) {
		my $ledger = &power_takeover_state();
		my %seen = map { ($_->{'unit'} // '') => 1 } grep { ref $_ eq 'HASH' } @{$ledger};
		for my $record (@{$records}) {
			next unless ref $record eq 'HASH';
			my $unit = $record->{'unit'} // '';
			next unless length $unit && !$seen{$unit};
			push @{$ledger}, { unit => $unit, enabled => $record->{'enabled'} ? 1 : 0 };
			$seen{$unit} = 1;
		}
		&power_takeover_state_save($ledger);
	}
	return $answer;
}

# Put back the daemons a takeover recorded. The ledger is cleared only when the
# helper says they are running again; a failed restore stays for the next
# uncheck, quit or start.
sub power_release_takeover {
	my $sleep = &power_sleep_release();
	my $ledger = &power_takeover_state();
	return { ok => 1, released => 0, units => [], restored => [], sleep => $sleep } unless @{$ledger};
	my $answer = &power_helper('restore', encode_json($ledger));
	&power_takeover_state_save([]) if ref $answer eq 'HASH' && $answer->{'ok'};
	return {
		%{ ref $answer eq 'HASH' ? $answer : { ok => 0, error => 'the power daemons could not be restored' } },
		released => scalar @{$ledger},
		units => [ map { $_->{'unit'} } @{$ledger} ],
		sleep => $sleep,
	};
}

# Who is writing the CPU and sleep knobs. JawnOS applies a plan for the current
# source; a competing daemon (power-profiles-daemon, TLP or auto-cpufreq) may
# still be running, and Auto deliberately leaves it in charge.
sub power_manager {
	return &power_helper('manager');
}

# The screen backlight is read from sysfs here so the panel and a Guide read do
# not need to spawn the helper for a one-line percentage. The helper is still
# the only writer.
sub power_brightness_read {
	my $root = &power_sysfs_root();
	my @dirs = grep { -d $_ && -e "$_/brightness" && -e "$_/max_brightness" }
		sort glob("$root/class/backlight/*");
	return { ok => 1, supported => 0, reason => 'this machine has no screen backlight' } unless @dirs;
	my $dir = $dirs[0];
	my $max = &power_number("$dir/max_brightness");
	my $raw = &power_number("$dir/actual_brightness");
	$raw = &power_number("$dir/brightness") unless defined $raw;
	return { ok => 1, supported => 0, reason => 'this backlight reports no brightness' }
		unless defined $max && $max > 0 && defined $raw;
	my $percent = int($raw * 100 / $max + 0.5);
	$percent = 0 if $percent < 0;
	$percent = 100 if $percent > 100;
	return { ok => 1, supported => 1, percent => $percent, path => "$dir/brightness" };
}

sub power_brightness_set {
	my ($percent) = @_;
	return { ok => 0, error => 'the brightness must be between 0 and 100' }
		unless defined $percent && $percent =~ /^\d{1,3}$/ && $percent >= 0 && $percent <= 100;
	$percent += 0;
	my $answer = &power_helper('brightness', $percent);
	my $result = { %{ ref $answer eq 'HASH' ? $answer : { ok => 0, error => 'the brightness helper failed' } } };
	$result->{'brightness'} = &power_brightness_read();
	return $result;
}

sub power_status {
	my $battery = &power_battery_read();
	my $config = &power_config();
	my $cpu = &power_cpu_read();
	# A machine with no pack stands on mains: before, it named the battery source
	# it did not have, so the battery plan was read and applied on a desktop.
	my $source = (!$battery->{'present'} || $battery->{'ac'}) ? 'ac' : 'battery';
	my $charge = &power_charge_read();
	# The saved ceiling is the person's intent; end is what the pack holds now,
	# which can lag until the watch puts it back. The app shows the choice.
	my $saved_charge = &power_charge_saved($config);
	$charge->{'saved'} = $saved_charge if $charge->{'supported'} && $saved_charge;
	my $idle_state = &power_idle_state();
	my $idle_cfg = ref $config->{'idle'} eq 'HASH' ? $config->{'idle'} : {};
	return {
		ok => 1,
		at => &subs::rightNow(),
		platform => &power_platform(),
		machine => &subs::device_setter() || '',
		source => $source,
		ac => $battery->{'ac'} ? 1 : 0,
		battery => $battery,
		cpu => $cpu,
		config => $config,
		plans => &power_plan_options(),
		applied => &power_last_applied(),
		sleep => &power_sleep_capabilities(),
		manager => &power_manager(),
		takeover => &power_takeover_state(),
		sleep_plan => &power_plan_valid($config->{$source}{'plan'}) ? $config->{$source}{'plan'} : 'balanced',
		charge => $charge,
		brightness => &power_brightness_read(),
		idle => {
			enabled => $idle_cfg->{'enabled'} ? 1 : 0,
			minutes => $idle_cfg->{'minutes'} ? $idle_cfg->{'minutes'} + 0 : 10,
			active => $idle_state->{'active'} ? 1 : 0,
			screen_off_since => $idle_state->{'screen_off_since'} ? $idle_state->{'screen_off_since'} + 0 : 0,
			source => $idle_state->{'source'} || '',
			plan => $idle_state->{'plan'} || '',
			phone_saver => &power_phone_saver_active() ? 1 : 0,
		},
	};
}

1;
