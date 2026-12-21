package subs;

# The Guide's power answers: the Power panel's own stored record on this
# machine - the saved plan and CPU limit for mains and battery, the saved
# charge ceiling, the low-battery guard and thermal guard settings, the sleep
# and display blocks each profile keeps, the last plan applied, and the
# battery sample the panel's own reader caches. Read-only and bounded.
#
# Sources, the same ones the Power panel renders from, read directly because a
# Domain sub may not call a Manager sub (t/49):
# - subs::power_config (the cache/file store the panel edits: auto/manage,
#   each source's plan/limit/boost, guard, thermal, boost_watts, charge.end,
#   sleep and the per-plan sleep profiles);
# - subs::power_last_applied (the applied row the panel's status line shows);
# - subs::power_takeover_state (the cached daemon ledger, counts only);
# - a direct cache_get of the battery sample the taskbar, Monitor and House
#   Levels readers cache under __president/battery/current. That cached row is
#   the "battery percent/charging/AC as the panel caches it": this module never
#   calls subs::battery_sample, which probes the bridge on a phone and sysfs on
#   a computer.
#
# Live probes are declined with their reason, never run here: the present
# battery reading when no cached sample exists (subs::power_battery_read /
# battery_sample), the CPU and thermal sensors and fan (subs::power_cpu_read),
# which sleep states the kernel offers (subs::power_sleep_capabilities), the
# pack's real charge-threshold support (subs::power_charge_read), and who
# writes the power knobs (subs::power_manager, a helper run). The Power window
# shows all of those live; they have no offline source in this record.
#
# Boundaries: the host computer's battery is this app's, but an embedded
# board's, watch's or deck's battery stays Embedded's, a phone's own battery
# stays Phone's, and screen brightness is read by the power brightness action
# rather than this stored record. Sleep and rest
# questions (last night, a schedule, a diary) stay the Clock's and the
# agenda's; the sleep mode here only speaks the stored Power settings. Every
# machine power action - sleep now, suspend, hibernate, shut down, restart -
# is an action, not a reading, and declines: the Power window's System power
# row and Sleep now button, and the staged power app actions, remain the only
# doors. Writing stays with the staged power actions (plan and charge) through
# help::power_intent_plan; nothing here writes, stages or invokes a route.
#
# The controller route is GET /manager/help/power_query (action_37754); the
# voice fast path is _voice_funnel_power_params in VoiceFunnel.pm.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_power_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	return $v;
}

sub _guide_power_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_power_config {
	my $config = eval { &subs::power_config() };
	return $config if ref $config eq 'HASH';
	my $default = eval { &subs::power_default_config() };
	return ref $default eq 'HASH' ? $default : {};
}

sub _guide_power_applied {
	my $applied = eval { &subs::power_last_applied() };
	return ref $applied eq 'HASH' ? $applied : {};
}

sub _guide_power_takeover {
	my $rows = eval { &subs::power_takeover_state() };
	return ref $rows eq 'ARRAY' ? $rows : [];
}

# The battery sample the panel's readers cache. A missing row is no reading:
# this never falls through to a live battery_sample/power_battery_read probe.
sub _guide_power_sample {
	my $sample = eval {
		&subs::cache_get({ app => '__president', context => 'battery', subcontext => 'current' });
	};
	return undef unless ref $sample eq 'HASH';
	my $pct = _guide_power_num($sample->{'percentage'});
	return undef unless defined $pct;
	my $now = eval { &subs::rightNow() };
	$now = _guide_power_num($now);
	my $sampled = _guide_power_num($sample->{'sampled'});
	my $age = (defined $sampled && defined $now && $sampled > 0 && $now >= $sampled)
		? int(($now - $sampled) / 1000) : undef;
	my $status = lc _guide_power_clean($sample->{'status'} // '');
	my $plugged = lc _guide_power_clean($sample->{'plugged'} // '');
	my $ac;
	if (exists $sample->{'ac'} && !ref $sample->{'ac'}) {
		$ac = $sample->{'ac'} ? 1 : 0;
	}
	elsif (length $plugged && $plugged !~ /^(?:unplugged|none|unknown)$/) {
		$ac = 1;
	}
	elsif ($status eq 'charging' || $status eq 'full') {
		$ac = 1;
	}
	elsif ($status eq 'discharging' || $status eq 'not charging') {
		$ac = 0;
	}
	my $present = exists $sample->{'present'}
		? ($sample->{'present'} ? 1 : 0)
		: (defined $pct ? 1 : 0);
	return {
		present    => $present,
		percentage => int($pct + 0.5),
		status     => $status,
		plugged    => $plugged,
		ac         => $ac,
		estimated  => ($sample->{'estimated'} ? 1 : 0),
		cable      => ($sample->{'cable'} ? 1 : 0),
		sampled    => $sampled,
		age        => $age,
		# battery_sample itself trusts a sample for ten minutes; older than
		# that is spoken as the last reading, never as the current one.
		stale      => (defined $age && $age > 600) ? 1 : 0,
		history    => (ref $sample->{'history'} eq 'ARRAY' ? scalar @{ $sample->{'history'} } : 0),
		source     => _guide_power_clean($sample->{'source'} // ''),
	};
}

sub _guide_power_plan_word {
	my ($plan) = @_;
	my $p = lc _guide_power_clean($plan);
	return 'Auto' if $p eq 'auto';
	return 'Power saver' if $p eq 'saver' || $p eq 'powersaver' || $p eq 'power saver';
	return 'Balanced' if $p eq 'balanced';
	return 'Performance' if $p eq 'performance';
	return length $p ? $p : 'Balanced';
}

sub _guide_power_source_word {
	my ($source) = @_;
	my $s = lc _guide_power_clean($source);
	return 'mains' if $s eq 'ac';
	return 'battery' if $s eq 'battery';
	return length $s ? $s : '';
}

sub _guide_power_when {
	my ($ms) = @_;
	return '' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/ && $ms > 0;
	$ms *= 1000 if $ms < 100000000000;
	my $when = localtime(int($ms / 1000))->strftime('%b %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

sub _guide_power_age_word {
	my ($seconds) = @_;
	return '' unless defined $seconds;
	$seconds = int($seconds);
	return 'just now' if $seconds < 60;
	return '1 minute ago' if $seconds < 120;
	return int($seconds / 60) . ' minutes ago' if $seconds < 3600;
	my $hours = int($seconds / 3600);
	return $hours . ($hours == 1 ? ' hour ago' : ' hours ago');
}

sub _guide_power_timeout_word {
	my ($minutes) = @_;
	my $m = _guide_power_num($minutes);
	return 'Never' unless defined $m && $m > 0;
	return int($m) == 1 ? '1 minute' : int($m) . ' minutes';
}

sub _guide_power_action_word {
	my ($action) = @_;
	my $a = lc _guide_power_clean($action);
	return 'suspends' if $a eq 'suspend';
	return 'suspends and locks' if $a eq 'suspend_lock' || $a eq 'suspend-lock';
	return 'hibernates' if $a eq 'hibernate';
	return 'hybrid-suspends' if $a eq 'hybrid_sleep' || $a eq 'hybrid-sleep';
	return 'shuts down' if $a eq 'poweroff' || $a eq 'power_off';
	return 'does nothing' if $a eq 'ignore';
	return length $a ? $a : 'suspends';
}

sub _guide_power_type_word {
	my ($type) = @_;
	my $t = lc _guide_power_clean($type);
	return 'Suspend' if $t eq 'suspend';
	return 'Hibernate' if $t eq 'hibernate';
	return 'Hybrid suspend' if $t eq 'hybrid_sleep' || $t eq 'hybrid-sleep';
	return 'Suspend then hibernate' if $t eq 'suspend_then_hibernate' || $t eq 'suspend-then-hibernate';
	return length $t ? $t : 'Suspend';
}

sub _guide_power_depth_word {
	my ($depth) = @_;
	my $d = lc _guide_power_clean($depth);
	return 'shallow s2idle' if $d eq 'shallow';
	return 'deep S3' if $d eq 'deep';
	return "the kernel's own choice" if $d eq 'auto';
	return length $d ? $d : 'shallow s2idle';
}

sub _guide_power_plan_entry {
	my ($config, $source) = @_;
	my $entry = ref $config->{$source} eq 'HASH' ? $config->{$source} : {};
	my $limit = _guide_power_num($entry->{'limit'});
	return {
		plan  => _guide_power_plan_word($entry->{'plan'}),
		limit => (defined $limit ? int($limit) : ($source eq 'battery' ? 70 : 100)),
		boost => ($entry->{'boost'} ? 1 : 0),
	};
}

sub _guide_power_plan_phrase {
	my ($config, $source) = @_;
	my $entry = _guide_power_plan_entry($config, $source);
	my $word = _guide_power_source_word($source);
	return 'the saved ' . $word . ' plan is ' . $entry->{'plan'}
		. ', with a ' . $entry->{'limit'} . ' percent CPU limit and boost '
		. ($entry->{'boost'} ? 'on' : 'off');
}

sub _guide_power_charge_phrase {
	my ($config) = @_;
	my $charge = ref $config->{'charge'} eq 'HASH' ? $config->{'charge'} : {};
	my $end = _guide_power_num($charge->{'end'});
	return 'no charge ceiling is saved, so the pack is left alone'
		unless defined $end && $end >= 50 && $end <= 100;
	return 'the saved charge ceiling is ' . int($end) . ' percent';
}

sub _guide_power_guard_phrase {
	my ($config) = @_;
	my $guard = ref $config->{'guard'} eq 'HASH' ? $config->{'guard'} : {};
	return 'the low-battery guard is off' unless $guard->{'enabled'};
	my $warn = _guide_power_num($guard->{'warn'});
	my $shutdown = _guide_power_num($guard->{'shutdown'});
	$warn = 10 unless defined $warn;
	$shutdown = 5 unless defined $shutdown;
	return 'the low-battery guard warns at ' . int($warn) . ' percent and shuts down at ' . int($shutdown) . ' percent';
}

sub _guide_power_thermal_phrase {
	my ($config) = @_;
	my $thermal = ref $config->{'thermal'} eq 'HASH' ? $config->{'thermal'} : {};
	return 'the thermal guard is off' unless $thermal->{'enabled'};
	my $target = _guide_power_num($thermal->{'target_c'});
	my $floor = _guide_power_num($thermal->{'floor_pct'});
	$target = 90 unless defined $target;
	$floor = 50 unless defined $floor;
	return 'the thermal guard targets ' . int($target) . ' degrees Celsius with a floor of ' . int($floor) . ' percent';
}

sub _guide_power_boost_phrase {
	my ($config) = @_;
	my $watts = _guide_power_num($config->{'boost_watts'});
	return 'the CPU power ceiling is the platform peak' unless defined $watts && $watts > 0;
	return 'the CPU power ceiling is ' . int($watts) . ' watts';
}

sub _guide_power_manage_phrase {
	my ($config) = @_;
	return 'JawnOS manages power' if $config->{'manage'};
	return 'the system manages power and JawnOS writes nothing';
}

sub _guide_power_auto_phrase {
	my ($config) = @_;
	return 'switching plans automatically is on' if $config->{'auto'};
	return 'switching plans automatically is off';
}

sub _guide_power_sleep_phrase {
	my ($block) = @_;
	$block = {} unless ref $block eq 'HASH';
	return 'screen off after ' . _guide_power_timeout_word($block->{'screen_timeout'})
		. ', sleep after ' . _guide_power_timeout_word($block->{'sleep_timeout'})
		. ', closing the lid ' . _guide_power_action_word($block->{'lid_action'})
		. ', the power button ' . _guide_power_action_word($block->{'power_action'} // 'poweroff')
		. ', sleep type ' . _guide_power_type_word($block->{'sleep_type'})
		. ' at ' . _guide_power_depth_word($block->{'suspend_depth'}) . ' depth';
}

sub _guide_power_battery_phrase {
	my ($sample) = @_;
	return 'the battery reading is not cached here, so I cannot say the charge without a live probe'
		unless ref $sample eq 'HASH';
	return 'no battery is reporting in the cached reading' unless $sample->{'present'};
	my $speech = 'the cached battery reading is ' . $sample->{'percentage'} . ' percent';
	my $status = $sample->{'status'} // '';
	$speech .= ', ' . $status if length $status;
	if (defined $sample->{'ac'}) {
		$speech .= $sample->{'ac'} ? ', on mains' : ', on battery';
	}
	$speech .= ', the cable is connected' if $sample->{'cable'};
	$speech .= ', estimated from voltage' if $sample->{'estimated'};
	if ($sample->{'stale'} && defined $sample->{'age'}) {
		$speech .= ' (the last cached reading, ' . _guide_power_age_word($sample->{'age'}) . ')';
	}
	elsif (defined $sample->{'age'} && $sample->{'age'} > 30) {
		$speech .= ' (as of ' . _guide_power_age_word($sample->{'age'}) . ')';
	}
	return $speech;
}

sub _guide_power_source_from_sample {
	my ($sample) = @_;
	return '' unless ref $sample eq 'HASH';
	return 'ac' if defined $sample->{'ac'} && $sample->{'ac'};
	return 'battery' if defined $sample->{'ac'} && !$sample->{'ac'};
	return '';
}

sub _guide_power_dropped {
	my ($mode) = @_;
	my %reason = (
		cpu           => 'I do not read the CPU speed, governor or policies here: the Power window reads them live, and this answer only speaks the stored power record.',
		cpu_profile   => 'I do not read the CPU speed, governor or policies here: the Power window reads them live, and this answer only speaks the stored power record.',
		governor      => 'I do not read the CPU governor here: the Power window reads it live.',
		frequency     => 'I do not read the CPU frequency here: the Power window reads it live.',
		speed         => 'I do not read the CPU speed here: the Power window reads it live.',
		thermal       => 'I do not read the thermal sensors or the guard\'s live state here: the Power window reads the package temperature and fan live, and this answer only speaks the saved target and floor.',
		temperature   => 'I do not read the thermal sensors here: the Power window reads the package temperature live.',
		temp          => 'I do not read the thermal sensors here: the Power window reads the package temperature live.',
		fan           => 'I do not read the fan speed here: the Power window reads it live.',
		manager       => 'I do not probe who is writing the power knobs here: that is a live helper run, and the Power window shows the answer.',
		managed_by    => 'I do not probe who is writing the power knobs here: that is a live helper run, and the Power window shows the answer.',
		daemons       => 'I do not probe the power daemons here: that is a live helper run, and the Power window shows the answer.',
		charge_support => 'I do not probe the pack\'s charge-threshold support here: that is a live sysfs read, and the Power window shows whether this pack offers the control.',
		uptime        => 'I do not keep an uptime reading in the Power record: it is a live clock, so I cannot answer that here.',
		sleep_now     => 'Sleeping now is an action, not a reading. The Power window\'s Sleep now button performs it, and I never put a machine to sleep from words.',
		suspend       => 'Suspending is an action, not a reading. The Power window\'s Sleep now button performs it, and I never suspend a machine from words.',
		hibernate     => 'Hibernating is an action, not a reading. The Power window\'s Sleep now button performs it, and I never hibernate a machine from words.',
		shutdown      => 'Shutting down is an action, not a reading. The Power window\'s System power row performs it, and I never shut a machine down from words.',
		restart       => 'Restarting is an action, not a reading. The Power window\'s System power row performs it, and I never restart a machine from words.',
		power_off     => 'Powering off is an action, not a reading. The Power window\'s System power row performs it, and I never power a machine off from words.',
		brightness    => 'Screen brightness is read by the power brightness action, not this stored power record.',
		display       => 'Screen brightness is read by the power brightness action, not this stored power record.',
		phone_battery => 'A phone\'s own battery reading is Phone\'s, not this machine\'s power record.',
		embedded_battery => 'An embedded board\'s, watch\'s or deck\'s battery is the Embedded app\'s, not this machine\'s power record.',
		board_battery => 'An embedded board\'s, watch\'s or deck\'s battery is the Embedded app\'s, not this machine\'s power record.',
		watch_battery => 'An embedded board\'s, watch\'s or deck\'s battery is the Embedded app\'s, not this machine\'s power record.',
	);
	return $reason{$mode};
}

# Answer one power question. $args: mode (status, battery, charging, plan,
# charge, sleep, profile, counts), name (ac/mains/battery for plan, or a plan
# name for sleep/profile), count, timestamp. Returns {ok, speech} or
# {ok => 0, error}. Read-only: nothing here writes, stages or runs a helper.
sub guide_power_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_power_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'status'      if $mode eq 'summary' || $mode eq 'overview' || $mode eq 'setup' || $mode eq 'power';
	$mode = 'battery'     if $mode eq 'battery_level' || $mode eq 'percent' || $mode eq 'percentage' || $mode eq 'level' || $mode eq 'charge_level';
	$mode = 'charging'    if $mode eq 'ac' || $mode eq 'mains' || $mode eq 'plugged' || $mode eq 'plugged_in';
	$mode = 'plan'        if $mode eq 'plans' || $mode eq 'power_plan' || $mode eq 'cpu_limit';
	$mode = 'charge'      if $mode eq 'charge_limit' || $mode eq 'charge_ceiling' || $mode eq 'threshold' || $mode eq 'charge_threshold';
	$mode = 'sleep'       if $mode eq 'sleep_settings' || $mode eq 'sleep_state' || $mode eq 'timers' || $mode eq 'display_sleep';
	$mode = 'profile'     if $mode eq 'applied' || $mode eq 'current_profile' || $mode eq 'in_use';
	$mode = 'counts'      if $mode eq 'count';

	my $dropped = _guide_power_dropped($mode);
	return { ok => 0, error => $dropped } if defined $dropped;

	my %known = map { $_ => 1 } qw(status battery charging plan charge sleep profile counts);
	return { ok => 0, error => 'I could not read that power question.' } unless $known{$mode};

	my $wanted = lc _guide_power_clean($args->{'name'} // '');
	my $config = _guide_power_config();
	my $applied = _guide_power_applied();
	my $sample = _guide_power_sample();
	my $source = _guide_power_source_from_sample($sample);

	if ($mode eq 'battery' || $mode eq 'charging') {
		return { ok => 0, error => $mode eq 'battery'
			? 'I only read the battery sample the panel caches, and there is no cached sample here; the live reading needs the panel\'s own probe.'
			: 'I only read the battery sample the panel caches, and there is no cached sample here, so I cannot tell whether the cable is connected; the live reading needs the panel\'s own probe.' }
			unless $sample;
		my $speech = _guide_power_battery_phrase($sample);
		$speech = 'Battery: ' . $speech . '.' if $mode eq 'battery';
		$speech = 'Power source: ' . $speech . '.' if $mode eq 'charging';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'charge') {
		return { ok => 1, speech => 'Charge ceiling: ' . _guide_power_charge_phrase($config) . '.' };
	}

	if ($mode eq 'plan') {
		my @parts;
		if ($wanted eq 'ac' || $wanted eq 'mains' || $wanted eq 'wall') {
			push @parts, _guide_power_plan_phrase($config, 'ac');
		}
		elsif ($wanted eq 'battery') {
			push @parts, _guide_power_plan_phrase($config, 'battery');
		}
		else {
			push @parts, _guide_power_plan_phrase($config, 'ac');
			push @parts, _guide_power_plan_phrase($config, 'battery');
		}
		push @parts, _guide_power_auto_phrase($config);
		push @parts, _guide_power_manage_phrase($config);
		push @parts, _guide_power_charge_phrase($config);
		push @parts, _guide_power_guard_phrase($config);
		push @parts, _guide_power_thermal_phrase($config);
		push @parts, _guide_power_boost_phrase($config);
		return { ok => 1, speech => 'Power plans: ' . join('; ', @parts) . '.' };
	}

	if ($mode eq 'sleep') {
		my $profiles = ref $config->{'profiles'} eq 'HASH' ? $config->{'profiles'} : {};
		my @parts;
		if (length $wanted) {
			my ($key) = grep { lc($_) eq $wanted || lc(_guide_power_plan_word($_)) eq $wanted } sort keys %{$profiles};
			if (defined $key) {
				push @parts, 'the ' . _guide_power_plan_word($key) . ' profile keeps ' . _guide_power_sleep_phrase($profiles->{$key});
				return { ok => 1, speech => 'Sleep and display: ' . join('; ', @parts) . '.' };
			}
			return { ok => 0, error => 'No saved power profile matches ' . _guide_power_clean($args->{'name'}) . '.' }
				unless $wanted eq 'shared' || $wanted eq 'default';
		}
		push @parts, 'the shared block keeps ' . _guide_power_sleep_phrase($config->{'sleep'});
		my @changed = grep { ref $profiles->{$_} eq 'HASH' } sort keys %{$profiles};
		if (@changed) {
			push @parts, 'profiles with their own block: ' . join(', ', map { _guide_power_plan_word($_) } @changed);
		}
		else {
			push @parts, 'no profile keeps its own block';
		}
		return { ok => 1, speech => 'Sleep and display: ' . join('; ', @parts) . '.' };
	}

	if ($mode eq 'profile') {
		my @parts;
		my $plan = _guide_power_clean($applied->{'plan'} // '');
		if (length $plan) {
			my $when = _guide_power_when($applied->{'at'});
			my $line = 'the last plan applied was ' . _guide_power_plan_word($plan);
			$line .= ' on ' . _guide_power_source_word($applied->{'source'}) if length _guide_power_source_word($applied->{'source'});
			$line .= ' at ' . $when if length $when;
			my $limit = _guide_power_num($applied->{'limit'});
			$line .= ', with a ' . int($limit) . ' percent CPU limit' if defined $limit;
			if (exists $applied->{'supported'} && !$applied->{'supported'}) {
				$line .= ', though this machine does not support applying it';
			}
			elsif (!$applied->{'ok'}) {
				$line .= (length(_guide_power_clean($applied->{'error'} // '')) ? ', refused: ' . _guide_power_clean($applied->{'error'}) : ', and it was not applied');
			}
			else {
				$line .= ', and it applied';
			}
			push @parts, $line;
		}
		else {
			push @parts, 'no plan has been applied from Power on this machine yet';
		}
		if ($wanted eq 'ac' || $wanted eq 'mains') {
			push @parts, _guide_power_plan_phrase($config, 'ac');
		}
		elsif ($wanted eq 'battery') {
			push @parts, _guide_power_plan_phrase($config, 'battery');
		}
		else {
			push @parts, _guide_power_plan_phrase($config, 'ac');
			push @parts, _guide_power_plan_phrase($config, 'battery');
		}
		return { ok => 1, speech => 'Power profile: ' . join('; ', @parts) . '.' };
	}

	if ($mode eq 'counts') {
		my $profiles = ref $config->{'profiles'} eq 'HASH' ? scalar keys %{ $config->{'profiles'} } : 0;
		my $takeover = scalar @{ _guide_power_takeover() };
		my $charge = _guide_power_charge_phrase($config);
		my $guard = ref $config->{'guard'} eq 'HASH' ? $config->{'guard'} : {};
		my $thermal = ref $config->{'thermal'} eq 'HASH' ? $config->{'thermal'} : {};
		my $speech = 'Power keeps 2 source plans (mains and battery), '
			. $profiles . ' profile' . ($profiles == 1 ? '' : 's') . ' with their own sleep block, '
			. ($charge =~ /^no / ? 'no saved charge ceiling' : '1 saved charge ceiling') . ', '
			. ($guard->{'enabled'} ? 'the low-battery guard on' : 'the low-battery guard off') . ', '
			. ($thermal->{'enabled'} ? 'the thermal guard on' : 'the thermal guard off') . ', '
			. ($sample ? 'a cached battery sample with ' . $sample->{'history'} . ' history point' . ($sample->{'history'} == 1 ? '' : 's') : 'no cached battery sample')
			. ', and ' . $takeover . ' stopped daemon' . ($takeover == 1 ? '' : 's') . ' in the takeover ledger';
		return { ok => 1, speech => ucfirst($speech) . '.' };
	}

	# status: the panel's own summary from the stored record.
	my @parts;
	push @parts, _guide_power_battery_phrase($sample);
	if (length $source) {
		push @parts, _guide_power_plan_phrase($config, $source);
	}
	else {
		push @parts, _guide_power_plan_phrase($config, 'ac');
		push @parts, _guide_power_plan_phrase($config, 'battery');
	}
	push @parts, _guide_power_manage_phrase($config);
	push @parts, _guide_power_charge_phrase($config);
	return { ok => 1, speech => 'Power: ' . join('; ', @parts) . '.' };
}

1;
