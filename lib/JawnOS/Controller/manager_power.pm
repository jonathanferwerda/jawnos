#!/usr/bin/perl
package Manager;

# manager_power: the Power app and the taskbar's battery read.
#
# The status route is deliberately outside the /manager/power prefix: it is
# read-only, and the taskbar widget must work for a resident session too. The
# window and the three writes live under /manager/power, which the tier table
# keeps at citizen - the same desk the Leave menu's power choices use.
use strict;
use warnings;
use utf8;

# GET /manager/power
sub action_53010 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $contents = $c->render_to_string(
		template => 'apps/power',
		status => eval { &subs::power_status() },
	);
	my $window = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'power',
		contents => $contents,
	}, $timestamp);
	$c->render(json => { window => $window });
}

# GET /manager/power_status
sub action_53011 {
	my $c = shift;
	# The taskbar's Power widget and the app's own windows ask for this, and the
	# reading walks /sys and the battery's own record, so it is taken once and
	# shared for a few seconds (see subs::poll_snapshot). A POST under
	# /manager/power drops it, so a plan applied a moment ago shows at once.
	my $answer = &subs::poll_snapshot({
		name  => 'power_status',
		ttl   => 3,
		build => sub {
			my $read = eval { &subs::power_status() };
			return $read if ref $read eq 'HASH' && $read->{'ok'};
			return { ok => 0, error => 'the power reading failed' };
		},
	});
	$answer = { ok => 0, error => 'the power reading failed' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# Resolve a machine card's key to the key the power log stored. An empty key or
# 'local' is this machine; a peer uuid from Process Monitor is its signatorial;
# a board chip id is already its key.
sub power_history_device_key {
	my ($raw) = @_;
	$raw = '' unless defined $raw && !ref $raw;
	$raw =~ s/^\s+|\s+$//g;
	$raw = substr($raw, 0, 255);
	my $me = eval { &subs::signatorial_designer() } || '';
	return $me if $raw eq '' || $raw eq 'local' || (length $me && $raw eq $me);
	my $row = eval {
		&subs::db_query('select signatorial from remote_machines where uuid = ? limit 1', $raw)->hashes->[0];
	};
	return $row->{'signatorial'} if ref $row eq 'HASH' && length($row->{'signatorial'} // '');
	return $raw;
}

# GET /manager/power/history?device=&range=&from=&to=&tier=
# The week history calculation for a machine or board card (docs/power-log.md).
sub action_58400 {
	my $c = shift;
	my $device = &power_history_device_key($c->param('device'));
	my $now = &subs::rightNow();
	my $to = $c->param('to');
	$to = $now unless defined $to && !ref $to && $to =~ /^\d{1,16}$/;
	my $from = $c->param('from');
	my $range = $c->param('range');
	if ((!defined $from || !length $from || $from !~ /^\d{1,16}$/)
		&& defined $range && !ref $range && $range =~ /^\d+(?:\.\d+)?$/ && $range > 0) {
		$from = $to - int($range * 86_400_000);
	}
	my $tier = $c->param('tier');
	my $result = eval {
		&subs::power_log_history($device, { from => $from, to => $to, tier => $tier });
	};
	$c->render(json => $result || { ok => 0, error => 'the power history could not be read' });
}

# POST /manager/webui_latency
#
# Browser-measured interaction latency in milliseconds: opening an appointment
# window, recording an appointment until its header shows the new timestamp,
# and opening other windows. Accepts one event's fields or a JSON { events: [] }
# batch and records each into webui_latency, updating its power_bucket bucket.
sub action_58401 {
	my $c = shift;
	my $body = eval { $c->req->json };
	$body = {} unless ref $body eq 'HASH';
	my @events;
	if (ref $body->{'events'} eq 'ARRAY') {
		@events = @{$body->{'events'}};
	}
	elsif (defined $c->param('kind') || defined $body->{'kind'}) {
		my %event;
		foreach my $key (qw(kind app ms at browser_tab_id device_id)) {
			my $value = defined $body->{$key} ? $body->{$key} : $c->param($key);
			$event{$key} = $value if defined $value;
		}
		@events = (\%event);
	}
	splice(@events, 100) if scalar @events > 100;
	my $now = &subs::rightNow();
	my $recorded = 0;
	foreach my $event ( @events ) {
		next unless ref $event eq 'HASH';
		my $result = eval {
			&subs::webui_latency_record({
				kind => $event->{'kind'},
				app => $event->{'app'},
				ms => $event->{'ms'},
				at => $event->{'at'},
				browser_tab_id => $event->{'browser_tab_id'},
				device_id => $event->{'device_id'},
				now => $now,
			});
		};
		$recorded++ if ref $result eq 'HASH' && $result->{'ok'};
	}
	$c->render(json => { ok => ($recorded ? 1 : 0), recorded => $recorded });
}

# POST /manager/power/plan
#
# Saving a source's plan is also the moment to use it, when that source is the
# one the machine is on. The other source's plan is simply stored for the day
# the cable changes.
sub action_53012 {
	my $c = shift;
	my $result = eval {
		&subs::power_plan_set(
			$c->param('source'),
			$c->param('plan'),
			$c->param('limit'),
			$c->param('boost'),
		);
	};
	$c->render(json => $result || { ok => 0, error => 'the plan could not be saved' });
}

# POST /manager/power/auto
sub action_53013 {
	my $c = shift;
	my $on = ($c->param('auto') || '') =~ /^(?:1|yes|on|true)$/i ? 1 : 0;
	$c->render(json => eval { &subs::power_auto_set($on) } || { ok => 0, error => 'the setting could not be saved' });
}

# POST /manager/power/apply
sub action_53014 {
	my $c = shift;
	$c->render(json => eval { &subs::power_apply_current() } || { ok => 0, error => 'the plan could not be applied' });
}

# POST /manager/power/sleep
#
# The sleep and display block saves as one row because the four choices are
# written together: one logind drop-in and one screen timer.
sub action_53015 {
	my $c = shift;
	my %params;
	for my $key (qw(screen_timeout sleep_timeout lid_action power_action sleep_type suspend_depth adaptive_brightness)) {
		my $value = $c->param($key);
		$params{$key} = $value if defined $value && length $value;
	}
	# A plan names the profile whose block is being edited; without it the
	# save is the shared fallback block, exactly as before.
	my $plan = $c->param('plan');
	$params{'plan'} = $plan if defined $plan && length $plan;
	my $result = eval { &subs::power_sleep_set(\%params) };
	$c->render(json => $result || { ok => 0, error => 'the sleep settings could not be saved' });
}

# POST /manager/power/sleep_now
sub action_53016 {
	my $c = shift;
	my $result = eval { &subs::power_sleep_now($c->param('type')) };
	$c->render(json => $result || { ok => 0, error => 'the machine could not be put to sleep' });
}

# POST /manager/power/charge
#
# The battery's charge ceiling. A pack without the attribute answers
# supported = 0, and the app hides the row rather than offering a dead control.
sub action_53017 {
	my $c = shift;
	my $result = eval { &subs::power_charge_set($c->param('end')) };
	$c->render(json => $result || { ok => 0, error => 'the charge limit could not be saved' });
}

# POST /manager/power/brightness
#
# The screen backlight's percent. A machine with no backlight answers
# supported = 0 and the app hides the row rather than offering a dead control.
sub action_58321 {
	my $c = shift;
	my $result = eval { &subs::power_brightness_set($c->param('percent')) };
	$c->render(json => $result || { ok => 0, error => 'the brightness could not be set' });
}

# POST /manager/power/manage
#
# The master switch beside the management line. On applies the saved plan at
# once; off only stores the setting, and the tick leaves the kernel alone.
sub action_53018 {
	my $c = shift;
	my $on = ($c->param('manage') || '') =~ /^(?:1|yes|on|true)$/i ? 1 : 0;
	my $result = eval { &subs::power_manage_set($on) };
	$c->render(json => $result || { ok => 0, error => 'the setting could not be saved' });
}

# POST /manager/power/guard
#
# The low-battery guard's switch. A controller and a computer draw it; a phone
# keeps Android's own handling and does not show it, though the stored value is
# harmless if the setting is carried there.
sub action_53019 {
	my $c = shift;
	my $enabled = $c->param('enabled');
	my $on = defined $enabled ? ($enabled =~ /^(?:1|yes|on|true)$/i ? 1 : 0) : undef;
	my $result = eval { &subs::power_guard_set($on, $c->param('warn'), $c->param('shutdown')) };
	$c->render(json => $result || { ok => 0, error => 'the guard setting could not be saved' });
}

# POST /manager/power/thermal
#
# The thermal guard: a target temperature and the floor the CPU may be slowed
# to. Saving applies it at once, so the CPU panel shows the new ceiling.
sub action_58319 {
	my $c = shift;
	my %params;
	for my $key (qw(enabled target_c floor_pct)) {
		my $value = $c->param($key);
		$params{$key} = $value if defined $value && length $value;
	}
	my $result = eval { &subs::power_thermal_set(\%params) };
	$c->render(json => $result || { ok => 0, error => 'the thermal guard could not be saved' });
}

# POST /manager/power/boost_watts
#
# The ceiling the Raise the CPU power limit switch may ask for. 0 means the
# platform peak; a laptop on a 45 W adapter sets a lower number.
sub action_58320 {
	my $c = shift;
	my $result = eval { &subs::power_boost_watts_set($c->param('watts')) };
	$c->render(json => $result || { ok => 0, error => 'the ceiling could not be saved' });
}

# POST /manager/power/idle
#
# The idle saver: after the screen has been off this many minutes, apply Power
# saver (and on a phone Android's battery saver plus the house phone saver) and
# put the saved plan back on wake. Turning it off restores the saved plan now.
sub action_58322 {
	my $c = shift;
	my %params;
	for my $key (qw(enabled minutes)) {
		my $value = $c->param($key);
		$params{$key} = $value if defined $value && length $value;
	}
	my $result = eval { &subs::power_idle_set(\%params) };
	$c->render(json => $result || { ok => 0, error => 'the idle setting could not be saved' });
}

1;
