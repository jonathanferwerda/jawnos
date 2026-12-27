#!/usr/bin/perl
#
# jawnos_power.pl - the fixed command set behind the Power app.
#
# The manager calls this with an argument list (never a shell) and encodes the
# answer as JSON. Every subcommand validates its own arguments, so a request
# value cannot become part of a command. The helper is the only code that writes
# /sys; a machine whose cpufreq files are root-owned runs it through `sudo -n`,
# which is how the live image's passwordless sudo is meant to be used.
#
#   status
#   apply <plan> <limit>       plan is auto|saver|balanced|performance
#   idle                       read the X display's idle time and DPMS state
#   settings <screen> <sleep> <lid> <type>
#   sleep <type>               type is suspend|hibernate|hybrid_sleep|suspend_then_hibernate
#   charge <end>               end is the battery's charge limit, 50..100
#   brightness [<percent>]     read the screen brightness, or set it 0..100
#   takeover                   stop a competing power daemon
#   restore <json>             put back the daemons a takeover recorded
#   manager                    name the power daemon still running, if any
#
# settings writes one logind drop-in (HandleLidSwitch*, LidSwitchIgnoreInhibited,
# IdleAction*) and sets the screen timer through gsettings or xset. Its fifth
# argument, own, makes JawnOS the lid owner: the desktop's own lid and
# power-button actions are recorded and replaced with the plan's action, and
# its seventh argument, depth, chooses the suspend depth (shallow/s2idle, deep
# S3, or auto to leave the kernel's choice alone). logind is
# written too, as the fallback when no desktop is there (a desktop's low-level
# handle-lid-switch inhibitor is always honoured, so it is the desktop that
# acts while it runs). A later settings call with own=0 puts all three back. sleep
# runs systemctl with one fixed word. Every subcommand validates its own
# arguments, so a request value cannot become part of a command.
#
# Every answer is a JSON object. A machine with no cpufreq control answers
# { ok => 1, supported => 0, reason => ... } rather than failing: "this machine
# cannot change its CPU speed" is a fact about the machine, not a broken request.

use strict;
use warnings;
use Cwd ();
use File::Path ();
use JSON::PP ();

my $ROOT = $ENV{'JAWNOS_POWER_SYSFS'} || '/sys';
$ROOT =~ s{/+$}{};
$ROOT = '/' if $ROOT eq '';

my $ETC = $ENV{'JAWNOS_POWER_ETC'} || '/etc';
$ETC =~ s{/+$}{};
$ETC = '/' if $ETC eq '';

my $DRY = $ENV{'JAWNOS_POWER_DRY_RUN'} ? 1 : 0;

my $JSON = JSON::PP->new->utf8(1)->canonical(1);

# Where the prior desktop lid action and the prior mem_sleep word are kept so a
# release can put the machine back. The lid record belongs to the session user;
# the depth record is written by the root pass that can open /sys.
my $HOME = $ENV{'HOME'} || '';
my $LID_STATE = $ENV{'JAWNOS_POWER_LID_STATE'}
	|| (length $HOME ? "$HOME/.local/state/jawnos/power-lid.json" : '');
my $DEPTH_STATE = $ENV{'JAWNOS_POWER_DEPTH_STATE'}
	|| (($ENV{'JAWNOS_POWER_RUN'} || '/run') . '/jawnos-power-mem-sleep.json');
my $RAPL_STATE = $ENV{'JAWNOS_POWER_RAPL_STATE'}
	|| (($ENV{'JAWNOS_POWER_RUN'} || '/run') . '/jawnos-power-rapl.json');

# What each plan asks the machine to do. The governor list is a preference
# order: the first one this kernel offers wins, so the same plan works on an
# Intel laptop (intel_pstate), an AMD one (amd-pstate) and an ARM handheld.
# The performance entry names the legacy governor; plan_writes swaps it for
# `powersave` plus EPP `performance` on a driver that exposes EPP.
# `dynamic_boost` is intel_pstate's own burst knob: enabled, the hardware may
# raise the clock above its usual ceiling for short periods, which is what makes
# Performance feel snappy without pinning every core (the legacy governor that
# starves the iGPU). It is written only where intel_pstate exposes it; the other
# plans turn it off so a Performance burst mode does not leak onto them.
# `auto` deliberately writes nothing - the kernel, or auto-cpufreq when it is
# installed, stays in charge.
my %PLAN = (
	auto => {
		governors => [],
		epp => '',
		turbo => undef,
	},
	saver => {
		governors => [qw(powersave conservative ondemand schedutil)],
		epp => 'power',
		turbo => 0,
		dynamic_boost => 0,
	},
	balanced => {
		governors => [qw(schedutil ondemand powersave performance)],
		epp => 'balance_performance',
		turbo => 1,
		dynamic_boost => 0,
	},
	performance => {
		governors => [qw(performance schedutil ondemand powersave)],
		epp => 'performance',
		turbo => 1,
		dynamic_boost => 1,
	},
);

# The firmware's own power profile, where the machine exposes one. On a laptop
# this is the embedded controller's fan curve and power-sharing rule, not the
# kernel's clock policy. Keeping it on Balanced while the CPU asks for
# Performance leaves the heat with no extra fan headroom and the graphics on
# the Balanced power share. `auto` leaves the firmware alone, exactly as it
# leaves the CPU.
my %FIRMWARE_PROFILE = (
	saver => [qw(low-power quiet)],
	balanced => [qw(balanced)],
	performance => [qw(performance)],
);

# The sleep and display choices. The lists mirror the domain's whitelists; the
# helper validates again so a direct run cannot write a value the app would not.
my @SCREEN_MINUTES = (0, 1, 2, 5, 10, 15, 30);
my @SLEEP_MINUTES = (0, 1, 2, 5, 10, 15, 30, 60);
my %LID_WORD = (
	suspend => 'suspend',
	suspend_lock => 'suspend',
	hibernate => 'hibernate',
	hybrid_sleep => 'hybrid-sleep',
	poweroff => 'poweroff',
	ignore => 'ignore',
);
my %SLEEP_WORD = (
	suspend => 'suspend',
	hibernate => 'hibernate',
	hybrid_sleep => 'hybrid-sleep',
	suspend_then_hibernate => 'suspend-then-hibernate',
);

sub emit {
	my ($data) = @_;
	print $JSON->encode($data);
	exit 0;
}

sub failure {
	my ($message) = @_;
	emit({ ok => 0, error => clean($message) || 'The power request failed.' });
}

sub clean {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return substr($text, 0, 300);
}

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub trim {
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

# The ACPI platform profile is optional: a desktop, a phone or an older kernel
# has no such file. Its choices differ by vendor (low-power/balanced/performance
# or quiet/balanced/performance), so the wanted value is the first name this
# machine actually offers.
sub firmware_path {
	my $path = "$ROOT/firmware/acpi/platform_profile";
	return -e $path ? $path : undef;
}

sub firmware_choices {
	my $path = "$ROOT/firmware/acpi/platform_profile_choices";
	return [] unless -e $path;
	return [ grep { length } split /\s+/, trim(slurp($path)) ];
}

sub firmware_wanted {
	my ($plan_name) = @_;
	my @wanted = @{ $FIRMWARE_PROFILE{$plan_name} || [] };
	return '' unless @wanted;
	my %has = map { $_ => 1 } @{ firmware_choices() };
	for my $name (@wanted) {
		return $name if $has{$name};
	}
	return '';
}

sub number {
	my ($path) = @_;
	my $value = trim(slurp($path));
	return undef unless $value =~ /^-?\d+(?:\.\d+)?$/;
	return $value + 0;
}

sub mhz {
	my ($khz) = @_;
	return undef unless defined $khz;
	return int($khz / 1000 + 0.5);
}

# A policy is one clock domain: policy0 on most kernels, cpu0/cpufreq on older
# ones. Both shapes are read, and a duplicate device is skipped by realpath.
sub policies {
	my @dirs = grep { -d } glob("$ROOT/devices/system/cpu/cpufreq/policy*");
	@dirs = grep { -d } glob("$ROOT/devices/system/cpu/cpu*/cpufreq") unless @dirs;
	my (%seen, @out);
	for my $dir (@dirs) {
		my $real = eval { Cwd::realpath($dir) } || $dir;
		next if $seen{$real}++;
		push @out, $dir;
	}
	return @out;
}

# Every RAPL package domain. A laptop often exposes both the MSR domain
# (intel-rapl:0) and an MMIO mirror (intel-rapl-mmio:0); the embedded controller
# enforces the MMIO one, so writing only the MSR domain can report success while
# the EC keeps the lower limit. Collect every package domain, not just the first,
# and let the caller write them all.
sub rapl_domains {
	my (%seen, @out);
	for my $pattern ("$ROOT/class/powercap/intel-rapl:*", "$ROOT/class/powercap/intel-rapl-mmio:*") {
		for my $dir (sort glob($pattern)) {
			next unless -d $dir;
			next unless trim(slurp("$dir/name")) =~ /^package-/;
			next unless -e "$dir/constraint_0_power_limit_uw" && -e "$dir/constraint_1_power_limit_uw";
			my $real = eval { Cwd::realpath($dir) } || $dir;
			next if $seen{$real}++;
			push @out, $dir;
		}
	}
	return @out;
}

# The first package domain, kept for callers that only need one reading.
sub rapl_package {
	my @domains = rapl_domains();
	return @domains ? $domains[0] : undef;
}

sub cpu_snapshot {
	my @policy = policies();
	my $first = $policy[0];
	my $snapshot = {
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
		firmware_profile => '',
		firmware_profiles => [],
		power_limit_supported => 0,
		power_limit_pl1 => undef,
		power_limit_pl2 => undef,
		power_limit_peak => undef,
		power_limit_domains => [],
	};
	# The firmware's answer is independent of cpufreq: read it before the policy
	# check so a machine without a governor still reports its platform profile.
	my $firmware = firmware_path();
	$snapshot->{'firmware_profile'} = trim(slurp($firmware)) if $firmware;
	$snapshot->{'firmware_profiles'} = firmware_choices();
	# The effective limit is the lowest PL1 any package domain enforces: a
	# laptop that exposes both the MSR and MMIO domains is held by whichever is
	# smaller, and the boost switch has to raise both to move it.
	my @rapl = rapl_domains();
	if (@rapl) {
		my (@pl1, @pl2, @peak, @keys);
		for my $dir (@rapl) {
			my $a = number("$dir/constraint_0_power_limit_uw");
			my $b = number("$dir/constraint_1_power_limit_uw");
			push @pl1, $a if defined $a;
			push @pl2, $b if defined $b;
			my $c = number("$dir/constraint_2_power_limit_uw");
			push @peak, $c if defined $c;
			(my $key = $dir) =~ s{.*/}{};
			push @keys, $key;
		}
		if (@pl1 && @pl2) {
			$snapshot->{'power_limit_supported'} = 1;
			$snapshot->{'power_limit_pl1'} = (sort { $a <=> $b } @pl1)[0];
			$snapshot->{'power_limit_pl2'} = (sort { $a <=> $b } @pl2)[0];
			$snapshot->{'power_limit_peak'} = (sort { $a <=> $b } @peak)[0] if @peak;
			$snapshot->{'power_limit_domains'} = \@keys;
		}
	}
	return $snapshot unless @policy;
	$snapshot->{'governor'} = trim(slurp("$first/scaling_governor"));
	$snapshot->{'governors'} = [ grep { length } split /\s+/, trim(slurp("$first/scaling_available_governors")) ];
	$snapshot->{'driver'} = trim(slurp("$first/scaling_driver"));
	$snapshot->{'epp'} = trim(slurp("$first/energy_performance_preference"));
	$snapshot->{'epp_available'} = [ grep { length } split /\s+/, trim(slurp("$first/energy_performance_available_preferences")) ];
	my $no_turbo = "$ROOT/devices/system/cpu/intel_pstate/no_turbo";
	my $boost = "$ROOT/devices/system/cpu/cpufreq/boost";
	if (-e $no_turbo) {
		$snapshot->{'turbo_control'} = 'intel_pstate/no_turbo';
		$snapshot->{'turbo'} = (trim(slurp($no_turbo)) eq '1') ? 0 : 1;
	}
	elsif (-e $boost) {
		$snapshot->{'turbo_control'} = 'cpufreq/boost';
		$snapshot->{'turbo'} = (trim(slurp($boost)) eq '0') ? 0 : 1;
	}
	my $dynamic = "$ROOT/devices/system/cpu/intel_pstate/hwp_dynamic_boost";
	$snapshot->{'dynamic_boost'} = (trim(slurp($dynamic)) eq '1') ? 1 : 0 if -e $dynamic;
	my ($cur, $n, $min, $max, $hardware_max) = (0, 0);
	for my $dir (@policy) {
		my $khz = number("$dir/scaling_cur_freq");
		if (defined $khz && $khz > 0) { $cur += $khz; $n++; }
		my $policy_min = number("$dir/scaling_min_freq");
		$policy_min = number("$dir/cpuinfo_min_freq") unless defined $policy_min;
		if (defined $policy_min) { $min = $policy_min if !defined $min || $policy_min < $min; }
		my $policy_max = number("$dir/scaling_max_freq");
		$policy_max = number("$dir/cpuinfo_max_freq") unless defined $policy_max;
		if (defined $policy_max) { $max = $policy_max if !defined $max || $policy_max > $max; }
		my $hard = number("$dir/cpuinfo_max_freq");
		if (defined $hard) { $hardware_max = $hard if !defined $hardware_max || $hard > $hardware_max; }
	}
	$snapshot->{'cur_mhz'} = $n ? int(($cur / $n) / 1000 + 0.5) : undef;
	$snapshot->{'min_mhz'} = mhz($min);
	$snapshot->{'max_mhz'} = mhz($max);
	$snapshot->{'hardware_max_mhz'} = mhz($hardware_max);
	return $snapshot;
}

sub pick_governor {
	my ($want, $available) = @_;
	my %has = map { $_ => 1 } @{$available};
	for my $name (@{$want}) {
		return $name if $has{$name};
	}
	return '';
}

sub epp_supported {
	my ($want, $available) = @_;
	return 0 unless defined $want && length $want;
	my %has = map { $_ => 1 } @{$available};
	return $has{$want} ? 1 : 0;
}

# Turn the plan and the speed limit into the exact set of files to write. This
# is separated from the writes so `apply` can refuse a partly-writable machine
# before it changes half the system.
# The speed ceiling every policy shares: percent of each policy's own range.
# The plan and the thermal guard both write through here, so a guard cap is
# the same shape as the plan's own limit.
sub limit_writes {
	my ($limit) = @_;
	$limit = 100 unless defined $limit && $limit =~ /^\d+$/;
	$limit += 0;
	my @writes;
	my $max_khz;
	for my $dir (policies()) {
		my $min = number("$dir/cpuinfo_min_freq");
		$min = number("$dir/scaling_min_freq") unless defined $min;
		my $max = number("$dir/cpuinfo_max_freq");
		$max = number("$dir/scaling_max_freq") unless defined $max;
		next unless defined $min && defined $max && $max > 0;
		my $wanted = $min + int(($max - $min) * $limit / 100);
		$wanted = $max if $limit >= 100 || $wanted > $max;
		$wanted = $min if $wanted < $min;
		push @writes, { path => "$dir/scaling_max_freq", value => $wanted, kind => 'limit' };
		$max_khz = $wanted if !defined $max_khz || $wanted > $max_khz;
	}
	return (\@writes, $max_khz);
}

sub plan_writes {
	my ($plan_name, $limit, $snapshot) = @_;
	my @policy = policies();
	my $plan = $PLAN{$plan_name};
	my @writes;
	my $governor = pick_governor($plan->{'governors'}, $snapshot->{'governors'});
	# On an EPP driver (intel_pstate active, amd-pstate-epp) the legacy
	# `performance` governor pins every core and spends the package power the
	# graphics needs: VAAPI decode and compositor work drop to a quarter of their
	# Balanced rate. EPP exists to replace it, so a Performance plan keeps the
	# powersave scaling governor and raises the energy preference instead. The
	# legacy governor is still used where the kernel exposes no EPP (acpi-cpufreq,
	# passive pstate). The EPP write must stay after the governor write: changing
	# the governor resets the preference to the driver's default.
	if ($plan_name eq 'performance'
		&& $snapshot->{'driver'} =~ /^(?:intel_pstate|amd-pstate)/i
		&& epp_supported($plan->{'epp'}, $snapshot->{'epp_available'})
		&& grep { $_ eq 'powersave' } @{ $snapshot->{'governors'} }) {
		$governor = 'powersave';
	}
	if (length $governor) {
		for my $dir (@policy) {
			push @writes, { path => "$dir/scaling_governor", value => $governor, kind => 'governor' };
		}
	}
	my $epp = '';
	if ($plan->{'epp'} && epp_supported($plan->{'epp'}, $snapshot->{'epp_available'})) {
		$epp = $plan->{'epp'};
		for my $dir (@policy) {
			next unless -e "$dir/energy_performance_preference";
			push @writes, { path => "$dir/energy_performance_preference", value => $epp, kind => 'epp' };
		}
	}
	my $turbo = '';
	if (defined $plan->{'turbo'} && length $snapshot->{'turbo_control'}) {
		$turbo = $plan->{'turbo'};
		if ($snapshot->{'turbo_control'} eq 'intel_pstate/no_turbo') {
			push @writes, { path => "$ROOT/devices/system/cpu/intel_pstate/no_turbo", value => ($turbo ? '0' : '1'), kind => 'turbo' };
		}
		else {
			push @writes, { path => "$ROOT/devices/system/cpu/cpufreq/boost", value => ($turbo ? '1' : '0'), kind => 'turbo' };
		}
	}
	# intel_pstate's dynamic boost, where the CPU exposes it, is the short-burst
	# turbo knob: this is what lets Performance reach turbo more often without the
	# legacy governor's per-core pin. Optional, like the firmware profile, so a
	# CPU or kernel without the file is a machine with nothing to set.
	my $dynamic_path = "$ROOT/devices/system/cpu/intel_pstate/hwp_dynamic_boost";
	if (defined $plan->{'dynamic_boost'}
		&& $snapshot->{'driver'} =~ /^intel_pstate/i
		&& -e $dynamic_path) {
		push @writes, {
			path => $dynamic_path,
			value => ($plan->{'dynamic_boost'} ? '1' : '0'),
			kind => 'dynamic_boost',
			optional => 1,
		};
	}
	my ($limit_writes, $max_khz) = limit_writes($limit);
	push @writes, @{$limit_writes};
	# The firmware profile is written first, and is optional: a machine without
	# the ACPI file (or without the wanted choice) is a machine with nothing to
	# set, not a failed plan. The CPU writes remain the all-or-nothing set.
	my $firmware = firmware_wanted($plan_name);
	my $firmware_path = firmware_path();
	unshift @writes, { path => $firmware_path, value => $firmware, kind => 'firmware', optional => 1 }
		if length $firmware && $firmware_path;
	return (\@writes, $governor, $epp, $turbo, $max_khz);
}

sub write_value {
	my ($path, $value) = @_;
	open my $fh, '>', $path or return 0;
	print {$fh} $value . "\n";
	close $fh;
	return 1;
}

# The pack's own ceiling. Not every battery exposes one, so a machine without
# charge_control_end_threshold says so instead of offering a write that lands
# nowhere.
sub charge_path {
	my @supply = grep { -d } glob("$ROOT/class/power_supply/*");
	my ($battery) = grep {
		my $type = lc(trim(slurp("$_/type")));
		$type eq 'battery' || -e "$_/capacity";
	} @supply;
	return undef unless $battery;
	my $path = "$battery/charge_control_end_threshold";
	return -e $path ? $path : undef;
}

sub charge {
	my ($end) = @_;
	my $path = charge_path();
	return emit({ ok => 0, supported => 0, reason => 'this battery has no charge threshold' }) unless $path;
	return failure('the charge limit must be between 50 and 100')
		unless defined $end && $end =~ /^\d+$/ && $end >= 50 && $end <= 100;
	$end += 0;
	return emit({ ok => 1, dry_run => 1, write => [ { path => $path, value => $end } ] }) if $DRY;
	# The same all-or-nothing preflight as apply: refuse before writing a byte,
	# so a root-owned attribute reports permission instead of a partial write.
	return emit({
		ok => 0,
		error => 'permission',
		needs_sudo => 1,
		targets => [$path],
	}) unless -w $path;
	return failure('could not write ' . $path) unless write_value($path, $end);
	return emit({ ok => 1, end => $end, path => $path });
}

# The screen backlight. The first backlight device with a brightness and
# max_brightness pair is the panel; a desktop or a headless machine has none
# and says so rather than failing. The percent the app speaks is the kernel's
# own brightness over its max, rounded to a whole percent.
sub backlight_dir {
	my @dirs = grep { -d $_ && -e "$_/brightness" && -e "$_/max_brightness" }
		sort glob("$ROOT/class/backlight/*");
	return @dirs ? $dirs[0] : undef;
}

sub brightness_read {
	my $dir = backlight_dir();
	return { ok => 1, supported => 0, reason => 'this machine has no screen backlight' } unless $dir;
	my $max = number("$dir/max_brightness");
	my $raw = number("$dir/actual_brightness");
	$raw = number("$dir/brightness") unless defined $raw;
	return { ok => 1, supported => 0, reason => 'this backlight reports no brightness' }
		unless defined $max && $max > 0 && defined $raw;
	my $percent = int($raw * 100 / $max + 0.5);
	$percent = 0 if $percent < 0;
	$percent = 100 if $percent > 100;
	return {
		ok => 1,
		supported => 1,
		percent => $percent,
		raw => $raw + 0,
		max => $max + 0,
		path => "$dir/brightness",
	};
}

sub brightness_set {
	my ($percent) = @_;
	return failure('the brightness must be between 0 and 100')
		unless defined $percent && $percent =~ /^\d{1,3}$/ && $percent >= 0 && $percent <= 100;
	$percent += 0;
	my $dir = backlight_dir();
	return emit({ ok => 1, supported => 0, reason => 'this machine has no screen backlight' }) unless $dir;
	my $max = number("$dir/max_brightness");
	return emit({ ok => 1, supported => 0, reason => 'this backlight reports no maximum brightness' })
		unless defined $max && $max > 0;
	my $path = "$dir/brightness";
	my $raw = int($percent * $max / 100 + 0.5);
	$raw = 0 if $raw < 0;
	$raw = $max if $raw > $max;
	return emit({ ok => 1, dry_run => 1, supported => 1, percent => $percent,
		write => [ { path => $path, value => $raw } ] }) if $DRY;
	return emit({
		ok => 0,
		error => 'permission',
		needs_sudo => 1,
		targets => [$path],
	}) unless -w $path;
	return failure('could not write ' . $path) unless write_value($path, $raw);
	my $after = brightness_read();
	return emit({
		ok => 1,
		supported => 1,
		percent => $after->{'percent'},
		raw => $after->{'raw'},
		max => $after->{'max'},
		path => $path,
	});
}

sub apply {
	my ($plan_name, $limit) = @_;
	$plan_name = '' unless defined $plan_name;
	$limit = '' unless defined $limit;
	return failure('unknown plan') unless $PLAN{$plan_name};
	return failure('the speed limit must be 25 to 100') unless $limit =~ /^\d+$/ && $limit >= 25 && $limit <= 100;
	$limit += 0;

	my $snapshot = cpu_snapshot();
	return emit({
		ok => 1,
		supported => 0,
		plan => $plan_name,
		limit => $limit,
		firmware_profile => $snapshot->{'firmware_profile'},
		reason => 'this machine has no cpufreq control',
	}) unless $snapshot->{'supported'};

	# Auto is the machine's own choice. Writing nothing is the whole point.
	return emit({
		ok => 1,
		supported => 1,
		plan => 'auto',
		limit => $limit,
		governor => $snapshot->{'governor'},
		epp => $snapshot->{'epp'},
		turbo => $snapshot->{'turbo'},
		dynamic_boost => $snapshot->{'dynamic_boost'},
		cur_mhz => $snapshot->{'cur_mhz'},
		min_mhz => $snapshot->{'min_mhz'},
		max_mhz => $snapshot->{'max_mhz'},
		firmware_profile => $snapshot->{'firmware_profile'},
		wrote => 0,
	}) if $plan_name eq 'auto';

	my ($writes, $governor, $epp, $turbo, $max_khz) = plan_writes($plan_name, $limit, $snapshot);
	# The optional firmware write never blocks a plan: a machine whose ACPI file
	# is read-only, or has no matching choice, still gets its CPU set. Only the
	# required writes take part in the all-or-nothing permission check.
	my @unwritable = grep { !$_->{'optional'} && !-w $_->{'path'} } @{$writes};
	if (@unwritable) {
		return emit({
			ok => 0,
			error => 'permission',
			needs_sudo => 1,
			targets => [ map { $_->{'path'} } @unwritable ],
		});
	}
	my (@failed, @skipped);
	my $wrote = 0;
	for my $write ( @{$writes} ) {
		if (write_value($write->{'path'}, $write->{'value'})) { $wrote++; }
		elsif ($write->{'optional'}) { push @skipped, $write->{'kind'}; }
		else { push @failed, $write->{'path'}; }
	}
	return failure('could not write: ' . join(', ', @failed)) if @failed;

	# Read the result back rather than claiming what was asked for: a governor
	# the kernel refuses (a policy with a fixed clock, a read-only CPU) would
	# otherwise look applied in the answer.
	my $after = cpu_snapshot();
	my %answer = (
		ok => 1,
		supported => 1,
		plan => $plan_name,
		limit => $limit,
		governor => $after->{'governor'},
		epp => $after->{'epp'},
		turbo => $after->{'turbo'},
		dynamic_boost => $after->{'dynamic_boost'},
		cur_mhz => $after->{'cur_mhz'},
		min_mhz => $after->{'min_mhz'},
		max_mhz => $after->{'max_mhz'},
		wrote => $wrote,
	);
	if ($after->{'firmware_profile'}) {
		$answer{'firmware_profile'} = $after->{'firmware_profile'};
	}
	$answer{'firmware_error'} = 'permission' if grep { $_ eq 'firmware' } @skipped;
	emit(\%answer);
}

sub status {
	my $snapshot = cpu_snapshot();
	emit({
		ok => 1,
		%{$snapshot},
	});
}

# The pair each package domain booted with, kept in /run so off can put every
# domain back. /run is cleared on a reboot, which is exactly the lifetime of
# "what the machine booted with".
sub rapl_prior_read {
	return {} unless length $RAPL_STATE;
	my $data = eval { JSON::PP::decode_json(slurp($RAPL_STATE)) };
	return ref $data eq 'HASH' ? $data : {};
}

sub rapl_prior_write {
	my ($prior) = @_;
	return 0 unless length $RAPL_STATE;
	(my $dir = $RAPL_STATE) =~ s{/[^/]+$}{};
	File::Path::make_path($dir) if length $dir;
	open my $fh, '>', $RAPL_STATE or return 0;
	print {$fh} $JSON->encode($prior);
	close $fh;
	return 1;
}

sub rapl_prior_clear {
	unlink $RAPL_STATE if length $RAPL_STATE;
	return 1;
}

# The package power limit (PL1/PL2) is the one CPU lever a laptop's firmware
# often leaves writable even when the vendor's own interface does not bind. On
# raises every package domain's PL1/PL2 to the platform's declared peak, capped
# at Intel's 55 W maximum turbo power for the U-series; off restores each
# domain's boot pair. Both the MSR domain and the MMIO mirror are written: the
# embedded controller enforces the MMIO one on a laptop that exposes both, so
# raising only the MSR limit moves nothing. A machine without intel-rapl says
# so instead of pretending it changed.
sub boost {
	my ($on, $watts) = @_;
	$on = defined $on ? $on : '';
	return failure('the boost switch must be 0 or 1') unless $on =~ /^[01]$/;
	$on += 0;
	my $ceiling = 0;
	$ceiling = $watts + 0 if defined $watts && $watts =~ /^\d+$/ && $watts > 0 && $watts <= 100;
	my @domains;
	for my $dir (rapl_domains()) {
		my $pl1 = number("$dir/constraint_0_power_limit_uw");
		my $pl2 = number("$dir/constraint_1_power_limit_uw");
		next unless defined $pl1 && defined $pl2;
		(my $key = $dir) =~ s{.*/}{};
		push @domains, {
			dir => $dir,
			key => $key,
			pl1 => $pl1,
			pl2 => $pl2,
			peak => number("$dir/constraint_2_power_limit_uw"),
		};
	}
	return emit({ ok => 1, supported => 0, reason => 'this machine exposes no package power limit' })
		unless @domains;

	my $prior = rapl_prior_read();
	my $captured = 0;
	if ($on) {
		for my $domain (@domains) {
			next if ref $prior->{$domain->{'key'}} eq 'HASH';
			$prior->{$domain->{'key'}} = { pl1 => $domain->{'pl1'}, pl2 => $domain->{'pl2'} };
			$captured = 1;
		}
		my $saved = $captured && !$DRY ? rapl_prior_write($prior) : 1;
		return emit({ ok => 0, error => 'permission', needs_sudo => 1, targets => [$RAPL_STATE] })
			unless $saved;
	}

	my @writes;
	for my $domain (@domains) {
		my $dir = $domain->{'dir'};
		my ($target1, $target2);
		if ($on) {
			my $peak = $domain->{'peak'};
			$peak = 55000000 if !defined $peak || $peak <= 0;
			$peak = 55000000 if $peak > 55000000;
			$peak = $ceiling * 1000000 if $ceiling && $peak > $ceiling * 1000000;
			my $saved = $prior->{$domain->{'key'}};
			my $base = ref $saved eq 'HASH' && defined $saved->{'pl1'} ? $saved->{'pl1'} : $domain->{'pl1'};
			$peak = $base if !$ceiling && $peak < $base;
			$target1 = $target2 = $peak;
		}
		else {
			my $saved = $prior->{$domain->{'key'}};
			next unless ref $saved eq 'HASH' && defined $saved->{'pl1'} && defined $saved->{'pl2'};
			$target1 = $saved->{'pl1'};
			$target2 = $saved->{'pl2'};
		}
		push @writes, { path => "$dir/constraint_0_power_limit_uw", value => int($target1), kind => 'power_limit' };
		push @writes, { path => "$dir/constraint_1_power_limit_uw", value => int($target2), kind => 'power_limit' };
	}
	my $keys = [ map { $_->{'key'} } @domains ];
	return emit({ ok => 1, supported => 1, on => 0, wrote => 0, domains => $keys, watts => $ceiling })
		if !@writes;
	return emit({ ok => 1, dry_run => 1, supported => 1, on => $on, write => \@writes, domains => $keys, watts => $ceiling }) if $DRY;
	my @unwritable = grep { !-w $_->{'path'} } @writes;
	if (@unwritable) {
		return emit({ ok => 0, error => 'permission', needs_sudo => 1, targets => [ map { $_->{'path'} } @unwritable ] });
	}
	my @failed;
	for my $write (@writes) {
		push @failed, $write->{'path'} unless write_value($write->{'path'}, $write->{'value'});
	}
	return failure('could not write the power limit') if @failed;
	rapl_prior_clear() if !$on;
	my $after = cpu_snapshot();
	emit({
		ok => 1,
		supported => 1,
		on => $on,
		pl1 => $after->{'power_limit_pl1'},
		pl2 => $after->{'power_limit_pl2'},
		peak => $after->{'power_limit_peak'},
		domains => $after->{'power_limit_domains'},
		watts => $ceiling,
	});
}

# The thermal guard's write: only the speed ceiling, so a guard step does not
# re-run the governor, EPP, turbo and firmware writes the plan already made.
sub limit {
	my ($percent) = @_;
	return failure('the speed limit must be 25 to 100')
		unless defined $percent && $percent =~ /^\d+$/ && $percent >= 25 && $percent <= 100;
	$percent += 0;
	my $snapshot = cpu_snapshot();
	return emit({ ok => 1, supported => 0, reason => 'this machine has no cpufreq control' })
		unless $snapshot->{'supported'};
	my ($writes, $max_khz) = limit_writes($percent);
	return emit({ ok => 1, supported => 1, limit => $percent, wrote => 0 }) unless @{$writes};
	return emit({ ok => 1, dry_run => 1, supported => 1, limit => $percent, write => $writes }) if $DRY;
	my @unwritable = grep { !-w $_->{'path'} } @{$writes};
	if (@unwritable) {
		return emit({ ok => 0, error => 'permission', needs_sudo => 1, targets => [ map { $_->{'path'} } @unwritable ] });
	}
	my $wrote = 0;
	for my $write (@{$writes}) {
		return failure('could not write: ' . $write->{'path'}) unless write_value($write->{'path'}, $write->{'value'});
		$wrote++;
	}
	emit({ ok => 1, supported => 1, limit => $percent, max_mhz => mhz($max_khz), wrote => $wrote });
}

# An absolute executable from PATH. The name is ours, never a request value.
sub command_path {
	my ($name) = @_;
	for my $dir (split /:/, ($ENV{'PATH'} // '/usr/bin:/bin')) {
		next unless length $dir;
		my $candidate = "$dir/$name";
		return $candidate if -x $candidate;
	}
	return undef;
}

# Run an argument list. exec with a list never involves a shell.
sub run_command {
	my (@args) = @_;
	return { ok => 1, command => \@args, dry_run => 1 } if $DRY;
	my $pid = fork();
	return { ok => 0, error => 'could not start ' . $args[0], command => \@args } unless defined $pid;
	if ($pid == 0) {
		exec { $args[0] } @args;
		exit 127;
	}
	waitpid($pid, 0);
	my $status = $? >> 8;
	return { ok => $status == 0 ? 1 : 0, command => \@args, status => $status };
}

# Run an argument list and keep its stdout. xfconf-query answers a read on
# stdout, and the answer is the only way to learn the desktop's current lid
# action before JawnOS changes it.
sub capture_command {
	my (@args) = @_;
	return { ok => 1, command => \@args, dry_run => 1, output => '' } if $DRY;
	my $pid = open(my $fh, '-|', @args);
	return { ok => 0, error => 'could not start ' . $args[0], command => \@args } unless defined $pid;
	local $/;
	my $output = <$fh> // '';
	close $fh;
	my $status = $? >> 8;
	return { ok => $status == 0 ? 1 : 0, command => \@args, status => $status, output => $output };
}

# A read-only command that runs even in a dry run: a dry run must not pretend
# the display or the desktop is absent.
sub read_command {
	my (@args) = @_;
	my $pid = open(my $fh, '-|', @args);
	return { ok => 0, output => '' } unless defined $pid;
	local $/;
	my $output = <$fh> // '';
	close $fh;
	my $status = $? >> 8;
	return { ok => $status == 0 ? 1 : 0, output => $output };
}

# The daemons that re-apply their own power profile. Once JawnOS writes the CPU
# and the sleep rules, a second daemon doing the same is two writers racing, so
# a real plan asks systemd to stop it. The unit is left enabled, so a reboot
# starts it again even if JawnOS never comes back; the power watch stops it
# again while JawnOS is managing a real plan. Plan `auto` leaves them alone:
# auto means the machine's own choice stays in charge.
my @TAKEOVER_UNITS = qw(power-profiles-daemon tlp auto-cpufreq);

sub takeover {
	my $systemctl = command_path('systemctl');
	return emit({ ok => 1, supported => 0, reason => 'no systemctl' }) unless $systemctl;
	return emit({
		ok => 1,
		dry_run => 1,
		command => [ map { [$systemctl, 'stop', $_] } @TAKEOVER_UNITS ],
	}) if $DRY;
	my (@stopped, @failed, @records);
	for my $unit (@TAKEOVER_UNITS) {
		my $active = run_command($systemctl, 'is-active', '--quiet', $unit);
		next unless $active->{'ok'};
		# Record what the daemon was before it is stopped: an enabled unit is
		# enabled and started again, a disabled one is only started. The note
		# outlives this run so a crash can still be undone.
		my $enabled = run_command($systemctl, 'is-enabled', '--quiet', $unit)->{'ok'} ? 1 : 0;
		my $run = run_command($systemctl, 'stop', $unit);
		if ($run->{'ok'}) {
			push @stopped, $unit;
			push @records, { unit => $unit, enabled => $enabled };
		}
		else { push @failed, $unit; }
	}
	# Disabling a unit is a root operation. Ask for the helper's own sudo retry
	# instead of reporting a failure a passwordless sudo could have fixed; the
	# retry skips the units this pass already stopped.
	return emit({
		ok => 0,
		error => 'permission',
		needs_sudo => 1,
		stopped => \@stopped,
		failed => \@failed,
		records => \@records,
	}) if @failed;
	return emit({ ok => 1, stopped => \@stopped, failed => [], records => \@records });
}

# Put back the daemons a takeover recorded. The list is JSON from the manager
# and every unit name is checked again here; an argument list never reaches a
# shell. A unit that is no longer installed is reported as missing, not as a
# failure, so a removed package cannot keep the ledger alive forever.
sub restore {
	my ($text) = @_;
	my $records = eval { JSON::PP::decode_json($text // '') };
	return failure('unreadable restore list') unless ref $records eq 'ARRAY';
	my @clean = grep {
		ref $_ eq 'HASH' && defined $_->{'unit'} && $_->{'unit'} =~ /^[A-Za-z0-9@._-]+$/
	} @{$records};
	return emit({ ok => 1, restored => [], failed => [], missing => [] }) unless @clean;
	my $systemctl = command_path('systemctl');
	return emit({ ok => 1, supported => 0, reason => 'no systemctl' }) unless $systemctl;
	if ($DRY) {
		return emit({
			ok => 1,
			dry_run => 1,
			command => [ map {
				$_->{'enabled'}
					? [$systemctl, 'enable', '--now', $_->{'unit'}]
					: [$systemctl, 'start', $_->{'unit'}]
			} @clean ],
		});
	}
	my (@restored, @failed, @missing);
	for my $record (@clean) {
		my $unit = $record->{'unit'};
		my $exists = run_command($systemctl, 'cat', '--no-pager', $unit);
		if (!$exists->{'ok'}) { push @missing, $unit; next; }
		my @args = $record->{'enabled'}
			? ($systemctl, 'enable', '--now', $unit)
			: ($systemctl, 'start', $unit);
		my $run = run_command(@args);
		if ($run->{'ok'}) { push @restored, $unit; }
		else { push @failed, $unit; }
	}
	return emit({
		ok => 0,
		error => 'permission',
		needs_sudo => 1,
		restored => \@restored,
		failed => \@failed,
		missing => \@missing,
	}) if @failed;
	return emit({ ok => 1, restored => \@restored, failed => [], missing => \@missing });
}

# Which of the competing daemons is still running. The Power app names the
# manager so a person can tell who is governing the machine, instead of
# guessing after a plan change.
sub manager {
	# A dry run reads nothing: run_command's own dry-run shortcut would make
	# every unit look active, which is the opposite of the truth.
	return emit({ ok => 1, supported => 1, units => [], dry_run => 1 }) if $DRY;
	my $systemctl = command_path('systemctl');
	return emit({ ok => 1, supported => 0, units => [] }) unless $systemctl;
	my @active = grep { run_command($systemctl, 'is-active', '--quiet', $_)->{'ok'} } @TAKEOVER_UNITS;
	emit({ ok => 1, supported => 1, units => \@active });
}

# A logind drop-in is one small file. The docked case is always ignore: the
# lid row is about a real lid, not a dock that reports itself closed.
sub logind_text {
	my ($sleep, $lid, $type, $own, $power) = @_;
	my $idle = $sleep > 0 ? $SLEEP_WORD{$type} : 'ignore';
	my $sec = $sleep > 0 ? $sleep . 'min' : 'infinity';
	my $lidword = $LID_WORD{$lid};
	my $powerword = $LID_WORD{$power};
	my $inhibit = $own ? 'no' : 'yes';
	return join('',
		"# Written by JawnOS Power. This file is replaced when the settings change.\n",
		"[Login]\n",
		"HandleLidSwitch=$lidword\n",
		"HandleLidSwitchExternalPower=$lidword\n",
		"HandleLidSwitchDocked=ignore\n",
		"LidSwitchIgnoreInhibited=$inhibit\n",
		"HandlePowerKey=$powerword\n",
		"PowerKeyIgnoreInhibited=$inhibit\n",
		"IdleAction=$idle\n",
		"IdleActionSec=$sec\n",
	);
}

sub write_logind {
	my ($sleep, $lid, $type, $own, $power) = @_;
	my $dir = "$ETC/systemd/logind.conf.d";
	my $path = "$dir/jawnos-power.conf";
	my $text = logind_text($sleep, $lid, $type, $own, $power);
	my $changed = (slurp($path) eq $text) ? 0 : 1;
	my $reloaded = 0;
	if ($changed && !$DRY) {
		eval { File::Path::make_path($dir) };
		open my $fh, '>', $path
			or return { ok => 0, error => 'permission', needs_sudo => 1, path => $path };
		print {$fh} $text;
		close $fh;
		# logind reads its drop-ins at start and on reload; without this a
		# changed lid or idle rule would wait for the next reboot.
		my $systemctl = command_path('systemctl');
		if ($systemctl) {
			my $run = run_command($systemctl, 'reload', 'systemd-logind');
			$reloaded = $run->{'ok'} ? 1 : 0;
		}
	}
	return { ok => 1, path => $path, changed => $changed, reloaded => $reloaded, text => $text };
}

# The desktop's own lid and power-button handlers. XFCE keeps low-level block
# inhibitors on both (handle-lid-switch, handle-power-key), and systemd-logind
# always honours those whatever LidSwitchIgnoreInhibited says. So while the
# desktop runs it is the only handler that can act: setting its action to 0
# leaves the lid and the power button dead. JawnOS therefore records the
# desktop's current values and writes the plan's own action in their place; the
# logind drop-in is the fallback for a session with no desktop. A release puts
# the recorded values back.
sub key_props {
	return (
		[ 'xfce4-power-manager', '/xfce4-power-manager/lid-action-on-ac', 'ac' ],
		[ 'xfce4-power-manager', '/xfce4-power-manager/lid-action-on-battery', 'battery' ],
		[ 'xfce4-power-manager', '/xfce4-power-manager/power-button-action', 'power' ],
	);
}

# The screensaver is the lock on an XFCE session. Suspend + Lock asks it to lock
# whenever the machine sleeps; the power manager's own switch is what its suspend
# path reads.
sub lock_props {
	return (
		[ 'xfce4-screensaver', '/xfce4-screensaver/saver/enabled' ],
		[ 'xfce4-screensaver', '/xfce4-screensaver/lock/sleep-activation' ],
		[ 'xfce4-power-manager', '/xfce4-power-manager/lock-screen-suspend-hibernate' ],
	);
}

sub lid_prior_read {
	return {} unless length $LID_STATE;
	my $data = eval { JSON::PP::decode_json(slurp($LID_STATE)) };
	return ref $data eq 'HASH' ? $data : {};
}

sub lid_prior_write {
	my ($prior) = @_;
	return 0 unless length $LID_STATE;
	(my $dir = $LID_STATE) =~ s{/[^/]+$}{};
	File::Path::make_path($dir) if length $dir;
	open my $fh, '>', $LID_STATE or return 0;
	print {$fh} $JSON->encode($prior);
	close $fh;
	return 1;
}

sub xfconf_get {
	my ($channel, $path) = @_;
	my $xfconf = command_path('xfconf-query');
	return undef unless $xfconf;
	my $run = capture_command($xfconf, '-c', $channel, '-p', $path);
	return undef unless $run->{'ok'};
	my $value = trim($run->{'output'});
	return $value =~ /^\d+$/ ? $value + 0 : undef;
}

sub xfconf_set {
	my ($channel, $path, $value) = @_;
	my $xfconf = command_path('xfconf-query');
	return 0 unless $xfconf;
	return run_command($xfconf, '-c', $channel, '-p', $path, '-s', $value)->{'ok'} ? 1 : 0;
}

# xfce4-power-manager's action codes: nothing, suspend, hibernate, shut down.
# It has no hybrid state, so a hybrid action suspends.
my %XFCE_ACTION = (
	ignore => 0,
	suspend => 1,
	suspend_lock => 1,
	hibernate => 2,
	hybrid_sleep => 1,
	suspend_then_hibernate => 1,
	poweroff => 3,
);

sub own_lid {
	my ($lid, $power) = @_;
	return { ok => 1, skipped => 1, reason => 'the root pass leaves the desktop to the session' }
		if $ENV{'SUDO_USER'};
	return { ok => 1, supported => 0, reason => 'no session state path' } unless length $LID_STATE;
	my @props = key_props();
	my (%current, @found);
	for my $prop (@props) {
		my ($channel, $path, $key) = @{$prop};
		my $value = xfconf_get($channel, $path);
		next unless defined $value;
		$current{$key} = $value;
		push @found, $key;
	}
	return { ok => 1, supported => 0, reason => 'no xfconf lid or power handler' } unless @found;
	# Keep the first record: a second own must not replace the values JawnOS
	# found with the zero it wrote.
	my $prior = lid_prior_read();
	for my $key (@found) {
		$prior->{$key} = $current{$key} if !exists $prior->{$key};
	}
	lid_prior_write($prior);
	my %wanted = (
		ac => $XFCE_ACTION{$lid},
		battery => $XFCE_ACTION{$lid},
		power => $XFCE_ACTION{$power},
	);
	my @changed;
	for my $prop (@props) {
		my ($channel, $path, $key) = @{$prop};
		next unless defined $current{$key};
		next unless defined $wanted{$key};
		push @changed, $key if xfconf_set($channel, $path, $wanted{$key});
	}
	return { ok => 1, supported => 1, prior => $prior, changed => \@changed };
}

sub release_lid {
	return { ok => 1, skipped => 1, reason => 'the root pass leaves the desktop to the session' }
		if $ENV{'SUDO_USER'};
	return { ok => 1, supported => 0, reason => 'no session state path' } unless length $LID_STATE;
	my $prior = lid_prior_read();
	return { ok => 1, supported => 0, reason => 'no lid record' } unless %{$prior};
	my @restored;
	for my $prop (key_props()) {
		my ($channel, $path, $key) = @{$prop};
		next unless defined $prior->{$key};
		push @restored, $key if xfconf_set($channel, $path, $prior->{$key});
	}
	unlink $LID_STATE;
	return { ok => 1, supported => 1, restored => \@restored };
}

sub ensure_lock {
	return { ok => 1, skipped => 1, reason => 'the root pass leaves the session settings to the user' }
		if $ENV{'SUDO_USER'};
	return { ok => 1, supported => 1, method => 'compositor', set => [],
		reason => 'jawnos-lock locks the JawnOS compositor session before sleep' }
		if compositor_session();
	return { ok => 1, supported => 1, method => 'swayidle', set => [],
		reason => 'swayidle locks the Sway session before sleep' }
		if sway_session();
	my @set;
	for my $prop (lock_props()) {
		my ($channel, $path) = @{$prop};
		push @set, $path if xfconf_set($channel, $path, 'true');
	}
	return { ok => 1, supported => @set ? 1 : 0, set => \@set };
}

# The suspend depth. /sys/power/mem_sleep offers s2idle and, on a machine whose
# firmware has real S3, deep. The default is s2idle, which leaves the machine
# warm and lets a controller wake it. Owning the machine means asking for deep
# and recording the word to put back.
sub depth_path {
	my $path = "$ROOT/power/mem_sleep";
	return -e $path ? $path : undef;
}

sub depth_current {
	my $text = slurp(depth_path() // '');
	my @words = $text =~ /([A-Za-z0-9_-]+)/g;
	my ($current) = $text =~ /\[([A-Za-z0-9_-]+)\]/;
	return (\@words, $current);
}

sub depth_prior_read {
	my $data = eval { JSON::PP::decode_json(slurp($DEPTH_STATE)) };
	return ref $data eq 'HASH' ? $data : {};
}

sub depth_prior_write {
	my ($prior) = @_;
	(my $dir = $DEPTH_STATE) =~ s{/[^/]+$}{};
	File::Path::make_path($dir) if length $dir;
	open my $fh, '>', $DEPTH_STATE or return 0;
	print {$fh} $JSON->encode($prior);
	close $fh;
	return 1;
}

sub deepen {
	my $path = depth_path();
	return { ok => 1, supported => 0, reason => 'this kernel has no mem_sleep' } unless $path;
	my ($words, $current) = depth_current();
	return { ok => 1, supported => 0, reason => 'this kernel offers no deep suspend' }
		unless grep { $_ eq 'deep' } @{$words};
	my $prior = depth_prior_read();
	$prior->{'word'} = $current if defined $current && !exists $prior->{'word'};
	depth_prior_write($prior) if defined $prior->{'word'};
	return { ok => 1, supported => 1, word => 'deep', changed => 0 } if ($current // '') eq 'deep';
	return { ok => 0, error => 'permission', needs_sudo => 1, path => $path }
		unless write_value($path, 'deep');
	return { ok => 1, supported => 1, word => 'deep', changed => 1 };
}

sub release_depth {
	my $path = depth_path();
	return { ok => 1, supported => 0, reason => 'this kernel has no mem_sleep' } unless $path;
	my $prior = depth_prior_read();
	return { ok => 1, supported => 0, reason => 'no depth record' } unless defined $prior->{'word'};
	my (undef, $current) = depth_current();
	if (($current // '') eq $prior->{'word'}) {
		unlink $DEPTH_STATE;
		return { ok => 1, supported => 1, word => $prior->{'word'}, changed => 0 };
	}
	return { ok => 0, error => 'permission', needs_sudo => 1, path => $path }
		unless write_value($path, $prior->{'word'});
	unlink $DEPTH_STATE;
	return { ok => 1, supported => 1, word => $prior->{'word'}, changed => 1 };
}

sub depth_prior_clear {
	unlink $DEPTH_STATE if length $DEPTH_STATE;
	return 1;
}

# Shallow is the kernel's own default. It stays warmer while asleep, but some
# firmware will not wake on a lid open from S3; keeping s2idle is what lets the
# lid (and a controller) wake the machine. No deep takeover is left to undo.
sub shallowen {
	my $path = depth_path();
	return { ok => 1, supported => 0, reason => 'this kernel has no mem_sleep' } unless $path;
	my ($words, $current) = depth_current();
	return { ok => 1, supported => 0, reason => 'this kernel does not offer s2idle' }
		unless grep { $_ eq 's2idle' } @{$words};
	depth_prior_clear();
	return { ok => 1, supported => 1, word => 's2idle', changed => 0 } if ($current // '') eq 's2idle';
	return { ok => 0, error => 'permission', needs_sudo => 1, path => $path }
		unless -w $path;
	return failure('could not write ' . $path) unless write_value($path, 's2idle');
	return { ok => 1, supported => 1, word => 's2idle', changed => 1 };
}

# Shallow keeps the lid able to wake the machine; deep saves the most power but
# some firmware cannot wake from S3 on a lid open. auto leaves the kernel's own
# choice alone.
sub depth_apply {
	my ($depth, $own) = @_;
	$depth = 'shallow' unless defined $depth && $depth =~ /^(?:shallow|deep|auto)$/;
	return shallowen() if $depth eq 'shallow';
	return $own ? deepen() : release_depth() if $depth eq 'deep';
	return $own
		? { ok => 1, skipped => 1, reason => 'the kernel keeps its suspend depth' }
		: release_depth();
}

# The JawnOS compositor has no xsettings or gsettings idle timer either:
# swayidle (kept alive by desktop/jawnos-idle) runs the idle notifications and
# the lock/DPMS commands are jawnos-lock and jawnos-compositor-ctl. Detect the
# compositor's user-only window socket; a PATH without those tools is never a
# compositor session.
sub compositor_session {
	return 0 unless command_path('swayidle') && command_path('jawnos-lock')
		&& command_path('jawnos-compositor-ctl');
	my $explicit = $ENV{'JAWNOS_COMPOSITOR_SOCKET'} || '';
	if (length $explicit) {
		return -S $explicit ? 1 : 0;
	}
	my $runtime = $ENV{'XDG_RUNTIME_DIR'} || ('/run/user/' . $<);
	return 0 unless length $runtime && -d $runtime;
	return -S "$runtime/jawnos-compositor.sock" ? 1 : 0;
}

# A Sway session has no xsettings or gsettings idle timer: swayidle (kept
# alive by desktop/jawnos-idle) owns DPMS and the compositor lock. The Manager
# worker often has only XDG_RUNTIME_DIR, so look for the compositor socket as
# well as the session variables. A PATH without swaymsg/swayidle (the unit
# tests' fake bin) is never a Sway session.
sub sway_session {
	return 0 unless command_path('swaymsg') && command_path('swayidle');
	return 1 if ($ENV{'WAYLAND_DISPLAY'} || '') ne '' && ($ENV{'SWAYSOCK'} || '') ne '';
	return 0 unless ($ENV{'WAYLAND_DISPLAY'} || '') ne '' || ($ENV{'XDG_SESSION_TYPE'} || '') eq 'wayland';
	my $runtime = $ENV{'XDG_RUNTIME_DIR'} || ('/run/user/' . $<);
	return 0 unless length $runtime && -d $runtime;
	for my $sock ( glob("$runtime/sway-ipc.*.sock") ) {
		return 1 if -S $sock;
	}
	return 0;
}

sub idle_state_path {
	return $ENV{'JAWNOS_IDLE_STATE_FILE'} if defined $ENV{'JAWNOS_IDLE_STATE_FILE'} && length $ENV{'JAWNOS_IDLE_STATE_FILE'};
	my $base = $ENV{'XDG_STATE_HOME'} || (length($HOME) ? "$HOME/.local/state" : '');
	return '' unless length $base;
	return "$base/jawnos/idle.json";
}

sub idle_state_write {
	my ($minutes, $lock_wanted) = @_;
	my $path = idle_state_path();
	return 0 unless length $path;
	(my $dir = $path) =~ s{/[^/]+$}{};
	File::Path::make_path($dir) if length $dir;
	my $json = $JSON->encode({
		screen_timeout => int($minutes || 0),
		lock_on_sleep => $lock_wanted ? 1 : 0,
	});
	open my $fh, '>', $path or return 0;
	print {$fh} $json;
	close $fh;
	return 1;
}

# The X display for the idle probe. The Manager worker usually has no DISPLAY
# (it is not a child of the desktop session), so fall back to the X socket.
sub x11_display {
	my $display = $ENV{'DISPLAY'};
	return $display if defined $display && length $display;
	my $dir = $ENV{'JAWNOS_X11_DIR'} || '/tmp/.X11-unix';
	for my $sock ( sort glob("$dir/X*") ) {
		if ($sock =~ m{/X(\d+)$}) { return ":$1"; }
	}
	return '';
}

# Read the display's user-idle time and DPMS state. The Python probe asks
# XScreenSaver and the DPMS extension directly; xprintidle + xset are the
# fallback. Output is a fact about this machine, never a write.
sub idle_probe {
	my $display = x11_display();
	emit({ ok => 1, supported => 0, method => 'x11', reason => 'no X display was found' })
		unless length $display;
	local $ENV{'DISPLAY'} = $display;
	if ((!defined $ENV{'XAUTHORITY'} || !length $ENV{'XAUTHORITY'}) && length $HOME && -e "$HOME/.Xauthority") {
		$ENV{'XAUTHORITY'} = "$HOME/.Xauthority";
	}
	my $python = command_path('python3') || command_path('python');
	# Any idle inhibitor is a media/screen-keep request (the JawnOS desktop
	# holds one while audio or video plays). It keeps the idle saver off.
	my $media_playing = 0;
	my $inhibit_bin = command_path('systemd-inhibit');
	if ($inhibit_bin) {
		my $list = read_command($inhibit_bin, '--list', '--no-pager', '--no-legend', '--what=idle');
		my $out = trim($list->{'output'});
		$media_playing = 1 if $list->{'ok'} && length $out && $out !~ /^No inhibitors/i;
	}
	my $dir = $0;
	$dir =~ s{/[^/]+$}{};
	$dir = '.' unless length $dir;
	my $probe = "$dir/jawnos_idle_x11.py";
	if ($python && -f $probe) {
		my $run = read_command($python, $probe);
		my $data = $run->{'ok'} ? eval { JSON::PP::decode_json($run->{'output'} || '') } : undef;
		if (ref $data eq 'HASH') {
			$data->{'ok'} = 1;
			$data->{'method'} ||= 'x11';
			$data->{'display'} = $display;
			$data->{'media_playing'} = $media_playing;
			emit($data);
		}
	}
	my $xprint = command_path('xprintidle');
	my $xset = command_path('xset');
	emit({ ok => 1, supported => 0, method => 'x11', reason => 'no X idle probe was found' })
		unless $xprint && $xset;
	my $idle_run = read_command($xprint);
	my $q_run = read_command($xset, 'q');
	my $idle_text = trim($idle_run->{'output'});
	my $idle = ($idle_run->{'ok'} && $idle_text =~ /^\d+$/) ? $idle_text + 0 : undef;
	my $monitor = ($q_run->{'ok'} && $q_run->{'output'} =~ /Monitor is (On|Off)/i) ? lc $1 : '';
	emit({ ok => 1, supported => 0, method => 'x11', reason => 'the X display did not report idle and DPMS state' })
		unless defined $idle && length $monitor;
	emit({
		ok => 1,
		supported => 1,
		method => 'x11',
		display => $display,
		idle_ms => $idle,
		dpms_on => ($monitor eq 'on') ? 1 : 0,
		screen_off => ($monitor eq 'off') ? 1 : 0,
		media_playing => $media_playing,
	});
}

# The screen timer is best effort and must never be claimed when neither tool
# exists. On Sway it is the idle policy file jawnos-idle watches; XFCE keeps
# DPMS in xfconf; gsettings owns a GNOME session; xset owns an X display.
sub apply_screen {
	my ($minutes, $lock_wanted) = @_;
	my $sec = $minutes * 60;
	if (compositor_session()) {
		my $path = idle_state_path();
		if ($DRY) {
			return { supported => 1, method => 'compositor', ok => 1, dry_run => 1, file => $path };
		}
		my $ok = idle_state_write($minutes, $lock_wanted);
		return {
			supported => 1,
			method => 'compositor',
			ok => $ok ? 1 : 0,
			file => $path,
			($ok ? () : (error => 'the idle policy file could not be written')),
		};
	}
	if (sway_session()) {
		my $path = idle_state_path();
		if ($DRY) {
			return { supported => 1, method => 'swayidle', ok => 1, dry_run => 1, file => $path };
		}
		my $ok = idle_state_write($minutes, $lock_wanted);
		return {
			supported => 1,
			method => 'swayidle',
			ok => $ok ? 1 : 0,
			file => $path,
			($ok ? () : (error => 'the idle policy file could not be written')),
		};
	}
	# XFCE keeps DPMS in xfconf and ignores GNOME's gsettings key. Prefer the
	# running xfce4-power-manager's own channel when it is there; DPMS sleep
	# goes to never so only the chosen off time darkens the panel.
	my $xfconf_bin = command_path('xfconf-query');
	if ($xfconf_bin) {
		my $read = read_command($xfconf_bin, '-c', 'xfce4-power-manager', '-p', '/xfce4-power-manager/dpms-on-ac-off');
		my $current = $read->{'ok'} ? trim($read->{'output'}) : '';
		if ($current =~ /^\d+$/) {
			my @sets = (
				[ 'xfce4-power-manager', '/xfce4-power-manager/dpms-on-ac-sleep', 0 ],
				[ 'xfce4-power-manager', '/xfce4-power-manager/dpms-on-ac-off', $minutes ],
				[ 'xfce4-power-manager', '/xfce4-power-manager/dpms-on-battery-sleep', 0 ],
				[ 'xfce4-power-manager', '/xfce4-power-manager/dpms-on-battery-off', $minutes ],
			);
			if ($DRY) {
				return {
					supported => 1,
					method => 'xfce',
					ok => 1,
					dry_run => 1,
					writes => [ map { { channel => $_->[0], path => $_->[1], value => $_->[2] } } @sets ],
				};
			}
			my (@changed, @failed);
			for my $set ( @sets ) {
				if (xfconf_set($set->[0], $set->[1], $set->[2])) { push @changed, $set->[1]; }
				else { push @failed, $set->[1]; }
			}
			return {
				supported => 1,
				method => 'xfce',
				ok => @failed ? 0 : 1,
				changed => \@changed,
				(@failed ? (failed => \@failed, error => 'xfconf could not set the XFCE screen timer') : ()),
			};
		}
	}
	my $gsettings = command_path('gsettings');
	if ($gsettings) {
		my $run = run_command($gsettings, 'set', 'org.gnome.desktop.session', 'idle-delay', $sec);
		return {
			supported => 1,
			method => 'gsettings',
			ok => $run->{'ok'} ? 1 : 0,
			command => $run->{'command'},
			($run->{'dry_run'} ? (dry_run => 1) : ()),
			($run->{'ok'} ? () : (error => 'gsettings could not set the screen delay')),
		};
	}
	my $xset = command_path('xset');
	if ($xset && length($ENV{'DISPLAY'} || '')) {
		my (@commands, $ok);
		$ok = 1;
		for my $args ([$xset, 's', $sec, $sec], [$xset, 'dpms', $sec, $sec, $sec]) {
			my $run = run_command(@{$args});
			push @commands, $run->{'command'};
			$ok = 0 unless $run->{'ok'};
		}
		return {
			supported => 1,
			method => 'xset',
			ok => $ok ? 1 : 0,
			commands => \@commands,
			($DRY ? (dry_run => 1) : ()),
			($ok ? () : (error => 'xset could not set the screen timer')),
		};
	}
	return { supported => 0, method => '', reason => 'no gsettings or xset display control was found' };
}

sub settings {
	my ($screen, $sleep, $lid, $type, $own, $power, $depth) = @_;
	return failure('unknown screen timeout')
		unless defined $screen && $screen =~ /^\d+$/ && (grep { $_ == $screen } @SCREEN_MINUTES);
	return failure('unknown sleep timeout')
		unless defined $sleep && $sleep =~ /^\d+$/ && (grep { $_ == $sleep } @SLEEP_MINUTES);
	return failure('unknown lid action') unless defined $lid && exists $LID_WORD{$lid};
	return failure('unknown sleep type') unless defined $type && exists $SLEEP_WORD{$type};
	$power = 'poweroff' unless defined $power && length $power;
	return failure('unknown power button action') unless exists $LID_WORD{$power};
	$own = $own ? 1 : 0;

	# Sudo retries the whole helper for the root-owned drop-in; the screen timer
	# and the desktop lid action belong to the session user and were already set
	# by the first run.
	my $screen_answer = $ENV{'SUDO_USER'}
		? { supported => 1, skipped => 1, reason => 'the screen timer is set in the session, not as root' }
		: apply_screen($screen, ($lid eq 'suspend_lock' || $power eq 'suspend_lock') ? 1 : 0);
	my $desktop_lid = $own ? own_lid($lid, $power) : release_lid();
	my $lock = ($lid eq 'suspend_lock' || $power eq 'suspend_lock')
		? ensure_lock()
		: { ok => 1, skipped => 1, reason => 'no lock requested' };
	my $logind = write_logind($sleep, $lid, $type, $own, $power);
	my $depth_answer = depth_apply($depth, $own);
	my %answer = (
		logind => $logind,
		screen => $screen_answer,
		desktop_lid => $desktop_lid,
		lock => $lock,
		suspend_depth => $depth_answer,
		sleep => {
			timeout => $sleep + 0,
			lid_action => $lid,
			power_action => $power,
			sleep_type => $type,
			suspend_depth => (defined $depth && $depth =~ /^(?:shallow|deep|auto)$/) ? $depth : 'shallow',
		},
	);
	my $needs_root = ref $depth_answer eq 'HASH' && $depth_answer->{'needs_sudo'} ? 1 : 0;
	if ($logind->{'ok'} && !$needs_root) {
		$answer{'ok'} = 1;
	}
	else {
		$answer{'ok'} = 0;
		$answer{'error'} = $logind->{'error'}
			|| (ref $depth_answer eq 'HASH' && $depth_answer->{'error'})
			|| 'the login settings could not be written';
		$answer{'needs_sudo'} = 1 if $logind->{'needs_sudo'} || $needs_root;
	}
	emit(\%answer);
}

sub sleep_now {
	my ($type) = @_;
	return failure('unknown sleep type') unless defined $type && exists $SLEEP_WORD{$type};
	my $systemctl = command_path('systemctl');
	return emit({ ok => 1, supported => 0, reason => 'systemctl is not installed' }) unless $systemctl;
	my $word = $SLEEP_WORD{$type};
	my $run = run_command($systemctl, $word);
	return emit({
		ok => 0,
		supported => 1,
		error => 'systemctl ' . $word . ' failed',
		command => $run->{'command'},
		status => $run->{'status'},
	}) unless $run->{'ok'};
	return emit({
		ok => 1,
		supported => 1,
		type => $type,
		word => $word,
		command => $run->{'command'},
		($run->{'dry_run'} ? (dry_run => 1) : ()),
	});
}

my $command = shift @ARGV // 'status';
if ($command eq 'status') {
	status();
}
elsif ($command eq 'idle') {
	idle_probe();
}
elsif ($command eq 'apply') {
	apply(shift @ARGV, shift @ARGV);
}
elsif ($command eq 'settings') {
	settings(shift @ARGV, shift @ARGV, shift @ARGV, shift @ARGV, shift @ARGV, shift @ARGV, shift @ARGV);
}
elsif ($command eq 'sleep') {
	sleep_now(shift @ARGV);
}
elsif ($command eq 'charge') {
	charge(shift @ARGV);
}
elsif ($command eq 'brightness') {
	my $arg = shift @ARGV;
	defined $arg && length $arg ? brightness_set($arg) : emit(brightness_read());
}
elsif ($command eq 'limit') {
	limit(shift @ARGV);
}
elsif ($command eq 'boost') {
	boost(shift @ARGV, shift @ARGV);
}
elsif ($command eq 'takeover') {
	takeover();
}
elsif ($command eq 'restore') {
	restore(shift @ARGV);
}
elsif ($command eq 'manager') {
	manager();
}
else {
	failure('unknown command');
}
