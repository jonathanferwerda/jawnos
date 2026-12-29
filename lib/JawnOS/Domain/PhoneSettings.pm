package subs;

# PhoneSettings: the phone's own display, night-filter and resolver settings
# through the app's `device.settings` bridge (WRITE_SECURE_SETTINGS), plus the
# phone power profiles that write them. A computer keeps its CPU plans in
# Power.pm; a phone has no public CPU governor, so its plans are these screen
# and radio settings instead.
#
# Every function is a thin wrapper: the app answers `{ ok, supported, granted,
# value|settings, error }`, and an old build or a missing grant degrades to
# `{ ok => 0, supported => 0 }` instead of taking the caller down.
use strict;
use warnings;
use utf8;

sub phone_settings_bridge_ok {
	my ($answer) = @_;
	return ref $answer eq 'HASH';
}

# One whitelisted setting from the app; undef when the bridge is silent.
sub phone_setting_read {
	my ($name) = @_;
	return undef unless defined $name && length $name;
	my $answer = eval { &subs::device_call('device.settings', { name => $name }, 3) };
	return undef unless ref $answer eq 'HASH';
	return $answer->{'value'} if $answer->{'ok'};
	return undef;
}

# Read every whitelisted row in one call, or {} without the bridge.
sub phone_settings_read {
	my $answer = eval { &subs::device_call('device.settings', {}, 3) };
	return {} unless ref $answer eq 'HASH';
	my $all = $answer->{'settings'};
	return ref $all eq 'HASH' ? { %{$all} } : {};
}

# Write one whitelisted setting. Returns { ok, supported, name, value, error }.
sub phone_setting_set {
	my ($name, $value) = @_;
	return { ok => 0, supported => 0, error => 'no setting name' }
		unless defined $name && length $name;
	$value = '' unless defined $value;
	my $answer = eval { &subs::device_call('device.settings', { name => $name, value => '' . $value }, 3) };
	return { ok => 0, supported => 0, name => $name, error => 'the phone bridge did not answer' }
		unless ref $answer eq 'HASH';
	my $ok = $answer->{'ok'} ? 1 : 0;
	my $err = $answer->{'error'} || '';
	my $supported = exists $answer->{'supported'} ? ($answer->{'supported'} ? 1 : 0)
		: ($err eq 'unsupported' ? 0 : 1);
	return {
		ok => $ok,
		supported => $supported,
		granted => exists $answer->{'granted'} ? ($answer->{'granted'} ? 1 : 0) : 1,
		name => $name,
		value => $answer->{'value'},
		error => $err,
	};
}

# The refresh-rate mode: auto (the panel's own choice), standard (60 Hz) or
# high (the panel's largest supported rate).
sub refresh_rate_phone_set {
	my ($mode) = @_;
	my $clean = defined $mode ? lc('' . $mode) : '';
	$clean =~ s/^\s+|\s+$//g;
	return { ok => 0, supported => 0, error => 'unknown refresh rate mode' }
		unless $clean eq 'auto' || $clean eq 'standard' || $clean eq 'high';
	return &phone_setting_set('refresh_rate', $clean);
}

sub refresh_rate_phone_read {
	return &phone_setting_read('refresh_rate');
}

# Adaptive brightness (Android's automatic brightness): yes turns it on, no
# turns the phone's manual mode back on. The app's brightness write leaves the
# mode manual, so a profile applies this selection after the percentage.
sub adaptive_brightness_phone_set {
	my ($on) = @_;
	return &phone_setting_set('adaptive_brightness', $on ? 'yes' : 'no');
}

sub adaptive_brightness_phone_read {
	return &phone_setting_read('adaptive_brightness');
}

# Whether this phone's bridge can carry adaptive brightness. A computer has no
# such control, and an older app build has no whitelist row for it.
sub adaptive_brightness_phone_supported {
	return 0 unless (&subs::device_setter() || '') eq 'mobile';
	my $value = &adaptive_brightness_phone_read();
	return defined $value ? 1 : 0;
}

# Brightness as a percentage (0..100).
sub brightness_phone_set {
	my ($percent) = @_;
	return { ok => 0, supported => 0, error => 'the brightness must be between 0 and 100' }
		unless defined $percent && $percent =~ /^\d{1,3}$/ && $percent >= 0 && $percent <= 100;
	return &phone_setting_set('brightness', $percent + 0);
}

sub brightness_phone_read {
	return &phone_setting_read('brightness');
}

# The night filter: 1 turns it on, 0 turns it off.
sub dark_mode_phone_set {
	my ($on) = @_;
	return &phone_setting_set('dark_mode', $on ? 'yes' : 'no');
}

sub dark_mode_phone_read {
	return &phone_setting_read('dark_mode');
}

# Android's own Battery saver through the same bridge method Power.pm's
# power_phone_battery_saver_set uses; this wrapper keeps only the shape the
# settings callers expect ({ value => 0|1 }).
sub battery_saver_phone_set {
	my ($on) = @_;
	my $answer = eval { &subs::device_call('power.battery_saver', { enabled => $on ? 1 : 0 }, 3) };
	return { ok => 0, supported => 0, error => 'the phone bridge did not answer' }
		unless ref $answer eq 'HASH';
	my $now = $answer->{'battery_saver'};
	my $value = defined $now ? ($now ? 1 : 0) : ($on ? 1 : 0);
	my $err = $answer->{'error'} || '';
	return {
		ok => $answer->{'ok'} ? 1 : 0,
		supported => exists $answer->{'supported'} ? ($answer->{'supported'} ? 1 : 0)
			: ($err eq 'unsupported' ? 0 : 1),
		battery_saver => $value,
		value => $value,
		changed => $answer->{'changed'} ? 1 : 0,
		error => $err,
	};
}

# Private DNS (DNS over TLS at the system resolver): off, opportunistic, or
# hostname with a dotted name. An empty mode leaves the setting alone.
sub private_dns_phone_set {
	my ($mode, $hostname) = @_;
	my $clean = defined $mode ? lc('' . $mode) : '';
	$clean =~ s/^\s+|\s+$//g;
	return { ok => 0, supported => 0, error => 'unknown private DNS mode' }
		unless $clean eq 'off' || $clean eq 'opportunistic' || $clean eq 'hostname';
	my $result = { ok => 1, supported => 1, mode => $clean };
	if ($clean eq 'hostname') {
		my $host = defined $hostname ? '' . $hostname : '';
		$host =~ s/^\s+|\s+$//g;
		my $wrote = &phone_setting_set('private_dns_hostname', $host);
		return { %{$wrote}, mode => $clean } unless $wrote->{'ok'};
		$result->{'hostname'} = $host;
	}
	my $wrote = &phone_setting_set('private_dns_mode', $clean);
	return { %{$wrote}, mode => $clean } unless $wrote->{'ok'};
	return $result;
}

# The current private DNS mode and hostname.
sub private_dns_phone_read {
	my $all = &phone_settings_read();
	return {
		mode => (defined $all->{'private_dns_mode'} ? $all->{'private_dns_mode'} : ''),
		hostname => (defined $all->{'private_dns_hostname'} ? $all->{'private_dns_hostname'} : ''),
	};
}

# What each phone power profile writes. performance raises the panel rate and
# brightness; balanced keeps the panel's own rate and a moderate brightness;
# saver drops both and turns the night filter and Android's Battery saver on.
# `dark_mode` is only stated where the profile means to change it, so a
# person's night filter is never flipped by Balanced or Performance.
our %phone_profile_settings = (
	auto        => {},
	saver       => { refresh_rate => 'standard', brightness => 40, adaptive_brightness => 'no', dark_mode => 'yes', battery_saver => 'yes' },
	balanced    => { refresh_rate => 'standard', brightness => 70, adaptive_brightness => 'no', battery_saver => 'no' },
	performance => { refresh_rate => 'high', brightness => 100, adaptive_brightness => 'no', battery_saver => 'no' },
);

sub phone_profile_settings {
	my ($plan) = @_;
	return {} unless defined $plan && $phone_profile_settings{$plan};
	return { %{ $phone_profile_settings{$plan} } };
}

# Apply one phone power profile through the bridge. A plan with no phone
# settings (auto) writes nothing and reports skipped.
sub phone_profile_apply {
	my ($plan, $adaptive) = @_;
	$plan = 'auto' unless defined $plan && length $plan;
	my $want = &phone_profile_settings($plan);
	return { ok => 1, supported => 1, plan => $plan, skipped => 'no phone settings for this plan', applied => {} }
		unless %{$want};
	# A profile block's own Adaptive brightness choice (from the Power page)
	# overrides the built-in default for this plan.
	$want->{'adaptive_brightness'} = $adaptive
		if defined $adaptive && $adaptive =~ /^(?:yes|no)$/;
	# Adaptive brightness means Android owns the level. Writing the profile's
	# fixed manual percentage in the same switch can be treated as an auto
	# override and flash the panel; leave the level to the system. Manual
	# profiles (adaptive no) keep the percentage write below.
	delete $want->{'brightness'}
		if ($want->{'adaptive_brightness'} // '') eq 'yes';
	my %applied;
	my @errors;
	my $supported = 1;
	my @names = sort grep { $_ ne 'adaptive_brightness' } keys %{$want};
	# Apply the final automatic/manual mode after the other display and radio
	# writes; manual profiles write their level first, while auto profiles omit
	# the fixed brightness level above.
	push @names, 'adaptive_brightness' if exists $want->{'adaptive_brightness'};
	foreach my $name (@names) {
		my $value = $want->{$name};
		my $answer = $name eq 'battery_saver' ? &battery_saver_phone_set($value eq 'yes' || $value eq '1')
			: $name eq 'refresh_rate' ? &refresh_rate_phone_set($value)
			: $name eq 'brightness' ? &brightness_phone_set($value)
			: $name eq 'adaptive_brightness' ? &adaptive_brightness_phone_set($value eq 'yes')
			: $name eq 'dark_mode' ? &dark_mode_phone_set($value eq 'yes')
			: &phone_setting_set($name, $value);
		$supported = 0 unless $answer->{'supported'};
		$applied{$name} = $answer->{'value'} if $answer->{'ok'} && exists $answer->{'value'} && defined $answer->{'value'};
		push @errors, ($answer->{'error'} || 'write_failed') unless $answer->{'ok'};
	}
	return {
		ok => @errors ? 0 : 1,
		supported => $supported,
		plan => $plan,
		applied => \%applied,
		error => @errors ? $errors[0] : '',
	};
}

1;
