package subs;

# The Guide's clock answers: the Clock panel's own stored state as the window
# paints it - the running timers on this machine, the house alarms and their
# next ring, a snoozed alarm, the clock's format and house time zone, the
# stored chime choice on each alarm and the chime/speak/mute flags on a timer,
# the finished and cancelled timers the list keeps until Clear finished, and
# counts over all of it. Read-only and bounded.
#
# Sources are the panel's own rows and settings, read directly (a Domain sub
# may not call Manager subs):
#   - alarms: the clock/alarms JSON on the single 'house' settings row every
#     machine reads (Pay2's clock_alarm_store_device). When that row is
#     missing, the same newest-first per-device rows clock_alarms_read migrates
#     from are read in memory and never written back; each row is normalized
#     with clock_normalize_alarm, exactly as the route's state read does.
#   - timers: the clock/timers JSON on this machine's own device row
#     (clock_timers_read), and the clock/notifications JSON on the 'house' row
#     (clock_notifications_read) for the shared Reminders. Both normalize with
#     clock_normalize_timer. A timer is a countdown in one hand; a reminder is
#     shared like an alarm.
#   - the clock's settings: misc/clock_format (24 or 12, the taskbar's own
#     row) and misc/clock_timezone through clock_zone_house, which reads the
#     house setting and falls back to the house's Eastern default.
#   - the chime: each alarm's stored `sound` from the alarm library, and each
#     timer's stored chime/speak/silent flags. There is no separate global
#     chime row, so none is invented.
# Next-ring arithmetic is clock_alarm_next_at: a snooze wins, only an enabled
# alarm is armed, and a skipped occurrence is not the next ring.
#
# Boundaries: reminders and alarms are CREATED by the remind/schedule lanes and
# by the Clock window, never here; the notifications app's notices are its own
# table (GuideNotifications), while a clock notification is the Reminders view
# this module reads. Agenda/appointments own the calendar and the free/busy
# window (the clock app action freebusy is GET /manager/appointment/freebusy,
# the appointment log's route - it is not a clock row), so a free/busy or
# appointment shape declines here. The world-clock list and the stopwatch are
# kept by the browser in localStorage, not in a server row, so they decline by
# name rather than being guessed at. Commands stay with the staged clock
# actions through help::clock_intent_plan: this answer never starts, stops,
# snoozes, rings or writes anything.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Mojo::JSON qw(decode_json);

my $DAY_NAME = [qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday)];

# Modes that name a state this house does not store server-side. They answer
# with the honest reason instead of guessing or reading a lookalike source.
my %UNBACKED = (
	world      => 'World clocks are kept by this browser, not by the Clock\'s stored state, so I cannot read them from here.',
	world_clock => 'World clocks are kept by this browser, not by the Clock\'s stored state, so I cannot read them from here.',
	stopwatch  => 'The stopwatch runs in this browser and keeps no stored row, so I cannot read it from here.',
	freebusy   => 'Free and busy windows belong to the calendar, not the Clock\'s stored state; ask the agenda or appointments instead.',
	ring       => 'A ring is played by the machine\'s own operating-system player; the Clock stores no live ring to read here.',
	live       => 'There is no live clock reading here - only the stored timers, alarms and settings the panel shows.',
);

sub _guide_clock_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_clock_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

# The stored format: misc/clock_format, 24 when the house has never chosen.
sub _guide_clock_format {
	my $format = eval { &subs::misc_setting('clock_format') };
	$format = _guide_clock_clean($format);
	return $format eq '12' ? '12' : '24';
}

# The clock's time zone in the person's words: the stored misc value when it
# names one, "this device's own zone" when it says local, otherwise the house
# default clock_zone_house reports.
sub _guide_clock_zone_text {
	my $raw = eval { &subs::misc_setting('clock_timezone') };
	$raw = _guide_clock_clean($raw);
	return 'this device\'s own zone' if $raw eq 'local';
	my $zone = eval { &subs::clock_zone_house() };
	$zone = _guide_clock_clean($zone);
	return length $zone ? $zone : 'America/New_York';
}

# The alarm list: the house row, or (when no house row exists yet) the same
# per-device rows clock_alarms_read would migrate, collected in memory only.
sub _guide_clock_alarms {
	my $raw = eval { &subs::setting_grabber({ app => 'clock', setting => 'alarms', device => 'house' }) };
	my @rows;
	if (defined $raw && length $raw) {
		my $list = eval { decode_json($raw) };
		@rows = ref $list eq 'ARRAY' ? @{$list} : ();
	}
	else {
		my $legacy = eval {
			&subs::db_query(
				'select value, device, server_time from settings where app = ? and setting = ? and device != ? order by cast(server_time as integer) asc',
				'clock', 'alarms', 'house',
			)->hashes;
		} || [];
		my $self = eval { &subs::signatorial_designer() } || '';
		my %seen;
		foreach my $r (@{ $legacy || [] }) {
			my $list = eval { decode_json($r->{'value'} || '') } || [];
			next unless ref $list eq 'ARRAY';
			foreach my $a (@{$list}) {
				next unless ref $a eq 'HASH';
				my $uuid = _guide_clock_clean($a->{'uuid'});
				next unless length $uuid;
				next if $seen{$uuid}++;
				my $alarm = &subs::clock_normalize_alarm($a);
				$alarm->{'machines'} = [ $self ] if !scalar @{ $alarm->{'machines'} || [] } && length $self;
				push @rows, $alarm;
			}
		}
	}
	return [ map {
		ref $_ eq 'HASH' ? &subs::clock_normalize_alarm($_) : ()
	} @rows ];
}

sub _guide_clock_timers {
	my $list = eval { &subs::clock_timers_read() } || [];
	return ref $list eq 'ARRAY' ? $list : [];
}

sub _guide_clock_reminders {
	my $list = eval { &subs::clock_notifications_read() } || [];
	return ref $list eq 'ARRAY' ? $list : [];
}

sub _guide_clock_next_at {
	my ($alarm, $now) = @_;
	return 0 unless ref $alarm eq 'HASH';
	return int(eval { &subs::clock_alarm_next_at($alarm, $now) } || 0);
}

# A stored alarm moment in the house zone, with the leading hour zero removed.
sub _guide_clock_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^\d+$/ && $ms > 0;
	my $text = eval { &subs::clock_zone_text(int($ms), undef, '%A, %B %d, %Y at %I:%M %p') } || '';
	$text =~ s/ 0(\d):/ $1:/;
	return length $text ? $text : 'an unknown time';
}

# An alarm's clock time in the stored format (24 when the house has no row).
sub _guide_clock_time_text {
	my ($alarm, $format) = @_;
	return 'an unknown time' unless ref $alarm eq 'HASH';
	my $hour = int($alarm->{'hour'} || 0);
	my $minute = int($alarm->{'minute'} || 0);
	$hour = 23 if $hour > 23;
	$minute = 59 if $minute > 59;
	if (($format // '24') eq '12') {
		my $suffix = $hour < 12 ? 'AM' : 'PM';
		my $twelve = $hour % 12;
		$twelve = 12 unless $twelve;
		return sprintf('%d:%02d %s', $twelve, $minute, $suffix);
	}
	return sprintf('%02d:%02d', $hour, $minute);
}

sub _guide_clock_days_text {
	my ($alarm) = @_;
	return 'an unknown day' unless ref $alarm eq 'HASH';
	my $at = int($alarm->{'at'} || 0);
	return 'on ' . _guide_clock_when($at) if $at > 0;
	my $date = _guide_clock_clean($alarm->{'date'});
	return 'on ' . $date if length $date;
	my @days = @{ $alarm->{'days'} || [] };
	return 'once' unless scalar @days;
	my @names = map { $DAY_NAME->[$_] // () } grep { defined && /^\d+$/ && $_ >= 0 && $_ <= 6 } @days;
	return 'once' unless scalar @names;
	return 'every ' . $names[0] if scalar @names == 1;
	return 'on ' . join(', ', @names[0 .. $#names - 1]) . ' and ' . $names[-1];
}

sub _guide_clock_span {
	my ($seconds) = @_;
	my $s = int($seconds || 0);
	$s = 0 if $s < 0;
	my $hours = int($s / 3600);
	my $minutes = int(($s % 3600) / 60);
	my $rest = $s % 60;
	my @parts;
	push @parts, $hours . ($hours == 1 ? ' hour' : ' hours') if $hours;
	push @parts, $minutes . ($minutes == 1 ? ' minute' : ' minutes') if $minutes;
	push @parts, $rest . ($rest == 1 ? ' second' : ' seconds') if $rest || !@parts;
	return join ' ', @parts;
}

sub _guide_clock_sound_name {
	my ($sound) = @_;
	$sound = _guide_clock_clean($sound);
	return '' unless length $sound;
	my $sounds = eval { &subs::clock_alarm_sounds() } || [];
	foreach my $row (@{ $sounds }) {
		next unless ref $row eq 'HASH';
		return $row->{'label'} if ($row->{'value'} // '') eq $sound && length($row->{'label'} // '');
	}
	my ($base) = $sound =~ m{([^/]+)\z};
	$base = _guide_clock_clean($base);
	$base =~ s/\.(?:mp3|ogg|oga|wav|m4a|aac|opus|flac)\z//i;
	$base =~ s/[-_]+/ /g;
	return length $base ? ucfirst $base : $sound;
}

sub _guide_clock_machine_label {
	my ($value) = @_;
	$value = _guide_clock_clean($value);
	return '' unless length $value;
	return 'Every machine' if $value eq 'all';
	my $known = eval { &subs::clock_machines() } || [];
	foreach my $m (@{ $known }) {
		next unless ref $m eq 'HASH';
		return $m->{'label'} if ($m->{'value'} // '') eq $value && length($m->{'label'} // '');
	}
	return $value;
}

sub _guide_clock_alarm_label {
	my ($alarm) = @_;
	return 'an alarm' unless ref $alarm eq 'HASH';
	my $label = _guide_clock_clean($alarm->{'label'});
	return length $label ? $label : 'Alarm';
}

sub _guide_clock_alarm_line {
	my ($alarm, $format, $now) = @_;
	my $speech = '\'' . _guide_clock_alarm_label($alarm) . '\' at '
		. _guide_clock_time_text($alarm, $format) . ', ' . _guide_clock_days_text($alarm);
	$speech .= $alarm->{'enabled'} ? '' : ' (off)';
	my $next = _guide_clock_next_at($alarm, $now);
	$speech .= ', next ' . _guide_clock_when($next) if $next > 0;
	my $snooze = int($alarm->{'snooze_until'} || 0);
	$speech .= ', snoozed until ' . _guide_clock_when($snooze) if $snooze > $now;
	return $speech;
}

sub _guide_clock_alarm_text {
	my ($alarm, $format, $now) = @_;
	my $speech = 'Alarm \'' . _guide_clock_alarm_label($alarm) . '\' at '
		. _guide_clock_time_text($alarm, $format) . ', ' . _guide_clock_days_text($alarm);
	$speech .= ', ' . ($alarm->{'enabled'} ? 'enabled' : 'off');
	my $next = _guide_clock_next_at($alarm, $now);
	$speech .= '; next ' . _guide_clock_when($next) if $next > 0;
	my $snooze = int($alarm->{'snooze_until'} || 0);
	$speech .= '; snoozed until ' . _guide_clock_when($snooze) if $snooze > $now;
	my $app = _guide_clock_clean($alarm->{'app'});
	if (length $app) {
		my $name = eval { &subs::format_name($app) } || $app;
		$speech .= '; linked to ' . $name;
	}
	my $sound = _guide_clock_sound_name($alarm->{'sound'});
	$speech .= '; sound ' . $sound if length $sound;
	$speech .= '; volume ' . int($alarm->{'volume'} || 0) . '%';
	$speech .= ', ramp ' . int($alarm->{'ramp'} || 0) . ' seconds';
	$speech .= ', snooze ' . int($alarm->{'snooze'} || 0) . ' minutes';
	my @machines = map { _guide_clock_machine_label($_) } @{ $alarm->{'machines'} || [] };
	@machines = grep { length } @machines;
	$speech .= '; shared with ' . join(', ', @machines) if @machines;
	return $speech . '.';
}

sub _guide_clock_timer_line {
	my ($timer, $now, $kindword) = @_;
	my $label = _guide_clock_clean($timer->{'label'}) || ($kindword eq 'reminder' ? 'Reminder' : 'Timer');
	my $speech = '\'' . $label . '\' ' . $kindword;
	my $ends = int($timer->{'ends_at'} || 0);
	if (($timer->{'state'} || '') eq 'running' && $ends > $now) {
		$speech .= ' with ' . _guide_clock_span(($ends - $now) / 1000) . ' left';
		$speech .= ' (at ' . _guide_clock_when($ends) . ')';
	}
	my @machines = map { _guide_clock_machine_label($_) } @{ $timer->{'machines'} || [] };
	@machines = grep { length } @machines;
	$speech .= ', rings ' . join(', ', @machines) if @machines && $kindword eq 'reminder';
	my $app = _guide_clock_clean($timer->{'app'});
	if (length $app) {
		my $name = eval { &subs::format_name($app) } || $app;
		$speech .= ', linked to ' . $name;
	}
	return $speech;
}

sub _guide_clock_history_line {
	my ($timer, $now) = @_;
	my $state = ($timer->{'state'} || '') eq 'done' ? 'finished' : 'cancelled';
	my $label = _guide_clock_clean($timer->{'label'}) || 'Timer';
	my $speech = '\'' . $label . '\' ' . $state;
	my $ended = int($timer->{'ended_at'} || 0);
	$speech .= ' at ' . _guide_clock_when($ended) if $ended > 0;
	$speech .= ' after ' . _guide_clock_span($timer->{'seconds'} || 0) if ($timer->{'seconds'} || 0) > 0;
	return $speech;
}

sub _guide_clock_match {
	my ($row, $want) = @_;
	return 1 unless length $want;
	my $hay = lc join ' ', _guide_clock_clean($row->{'label'} // ''),
		_guide_clock_clean($row->{'app'} // ''),
		(eval { &subs::format_name($row->{'app'}) } || '');
	return 0 unless index($hay, lc $want) >= 0;
	return 1;
}

# One alarm by its uuid or its label: an exact label first, then a loose one;
# two loose matches decline rather than guessing.
sub _guide_clock_find_alarm {
	my ($alarms, $name, $uuid) = @_;
	if (length $uuid) {
		my ($hit) = grep { (_guide_clock_clean($_->{'uuid'}) eq $uuid) } @{$alarms};
		return { ok => 1, alarm => $hit } if $hit;
		return { ok => 1, alarm => undef };
	}
	$name = _guide_clock_clean($name);
	return { ok => 0, error => 'Name an alarm to read.' } unless length $name;
	my $want = lc $name;
	$want =~ s/^(?:the|my|an?)\s+//;
	my @exact = grep { lc(_guide_clock_alarm_label($_)) eq $want } @{$alarms};
	if (scalar @exact == 1) {
		return { ok => 1, alarm => $exact[0] };
	}
	return { ok => 1, alarm => undef, ambiguous => 1 } if scalar @exact > 1;
	my @loose = grep { index(lc(_guide_clock_alarm_label($_)), $want) >= 0 } @{$alarms};
	return { ok => 1, alarm => $loose[0] } if scalar @loose == 1;
	return { ok => 1, alarm => undef, ambiguous => 1 } if scalar @loose > 1;
	return { ok => 1, alarm => undef };
}

sub _guide_clock_counts {
	my ($alarms, $timers, $reminders, $now) = @_;
	my $on = grep { $_->{'enabled'} } @{$alarms};
	my $snoozed = grep { int($_->{'snooze_until'} || 0) > $now } @{$alarms};
	my $running = grep { ($_->{'state'} || '') eq 'running' } @{$timers};
	my $ringing = grep { ($_->{'state'} || '') eq 'running' } @{$reminders};
	my $finished = grep { ($_->{'state'} || '') ne 'running' } @{$timers};
	my $done_rem = grep { ($_->{'state'} || '') ne 'running' } @{$reminders};
	return {
		alarms => scalar @{$alarms},
		on => scalar $on,
		snoozed => scalar $snoozed,
		running => scalar $running,
		reminders => scalar $ringing,
		finished => scalar($finished) + scalar($done_rem),
	};
}

# Answer one clock question. $args: mode (status, timers, reminders, remaining,
# alarms, alarm, next, snooze, settings, chimes, history, counts), name, uuid,
# q/search, count, timestamp. Returns {ok, speech} or {ok => 0, error}.
# Read-only: nothing here starts, stops, snoozes or rings anything.
sub guide_clock_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_clock_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'alarms' if $mode eq 'list' || $mode eq 'alarm_list';
	$mode = 'timers' if $mode eq 'timer' || $mode eq 'running' || $mode eq 'countdowns';
	$mode = 'reminders' if $mode eq 'reminder';
	$mode = 'alarm' if $mode eq 'one' || $mode eq 'detail';
	$mode = 'next' if $mode eq 'next_alarm';
	$mode = 'snooze' if $mode eq 'snoozed';
	$mode = 'settings' if $mode eq 'setting' || $mode eq 'format' || $mode eq 'timezone';
	$mode = 'chimes' if $mode eq 'chime' || $mode eq 'sounds';
	$mode = 'history' if $mode eq 'finished' || $mode eq 'timer_history';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'remaining' if $mode eq 'left' || $mode eq 'time_left';
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview';

	if (my $reason = $UNBACKED{$mode}) {
		return { ok => 0, error => $reason };
	}
	my %known = map { $_ => 1 }
		qw(status timers reminders remaining alarms alarm next snooze settings chimes history counts);
	return { ok => 0, error => 'I could not read that clock question.' } unless $known{$mode};

	my $now = _guide_clock_num($args->{'timestamp'});
	if (defined $now && $now > 0 && $now < 100000000000) {
		$now *= 1000;
	}
	$now = &subs::rightNow() unless defined $now && $now > 0;
	$now = int($now);

	my $count = _guide_clock_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $format = _guide_clock_format();
	my $alarms = _guide_clock_alarms();
	my $timers = _guide_clock_timers();
	my $reminders = _guide_clock_reminders();
	my $q = _guide_clock_clean($args->{'q'} // $args->{'search'});

	my @running_timers = grep { ($_->{'state'} || '') eq 'running' } @{$timers};
	my @running_reminders = grep { ($_->{'state'} || '') eq 'running' } @{$reminders};
	my @history = sort {
		($b->{'ended_at'} || 0) <=> ($a->{'ended_at'} || 0)
	} grep { ($_->{'state'} || '') ne 'running' } (@{$timers}, @{$reminders});

	if ($mode eq 'alarm') {
		my $found = _guide_clock_find_alarm($alarms, $args->{'name'}, _guide_clock_clean($args->{'uuid'}));
		return { ok => 0, error => $found->{'error'} } unless $found->{'ok'};
		return { ok => 1, speech => 'More than one alarm matches that name; name the alarm more exactly.' }
			if $found->{'ambiguous'};
		my $alarm = $found->{'alarm'};
		return { ok => 1, speech => 'No alarm matches that.' } unless $alarm;
		return { ok => 1, speech => _guide_clock_alarm_text($alarm, $format, $now) };
	}

	if ($mode eq 'next') {
		my ($next_alarm, $next_at);
		foreach my $alarm (@{$alarms}) {
			my $at = _guide_clock_next_at($alarm, $now);
			next unless $at > 0;
			if (!$next_at || $at < $next_at) {
				($next_at, $next_alarm) = ($at, $alarm);
			}
		}
		return { ok => 1, speech => 'No alarm is armed.' } unless $next_alarm;
		return { ok => 1, speech => 'Next alarm: \'' . _guide_clock_alarm_label($next_alarm)
			. '\' on ' . _guide_clock_when($next_at) . '.' };
	}

	if ($mode eq 'snooze') {
		my @snoozed = grep { int($_->{'snooze_until'} || 0) > $now } @{$alarms};
		return { ok => 1, speech => 'No alarm is snoozed.' } unless @snoozed;
		my @spoken = map {
			'\'' . _guide_clock_alarm_label($_) . '\' until ' . _guide_clock_when($_->{'snooze_until'})
		} @snoozed[0 .. (@snoozed < $count ? $#snoozed : $count - 1)];
		my $speech = 'Snoozed alarms (' . scalar(@snoozed) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@snoozed) - $count) . ' more' if @snoozed > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'settings') {
		return { ok => 1, speech => 'Clock: ' . ($format eq '12' ? '12-hour' : '24-hour') . ' format, '
			. _guide_clock_zone_text() . ' time zone.' };
	}

	if ($mode eq 'chimes') {
		my @alarm_parts;
		foreach my $alarm (@{$alarms}) {
			my $sound = _guide_clock_sound_name($alarm->{'sound'});
			next unless length $sound;
			push @alarm_parts, '\'' . _guide_clock_alarm_label($alarm) . '\' ' . $sound;
		}
		my @timer_parts;
		foreach my $timer (@running_timers, @running_reminders) {
			my $label = _guide_clock_clean($timer->{'label'}) || 'Timer';
			my $speech;
			if ($timer->{'silent'}) {
				$speech = 'muted';
			}
			else {
				my @flags;
				push @flags, 'chimes' if $timer->{'chime'};
				push @flags, 'says it' if $timer->{'speak'};
				$speech = @flags ? join(' and ', @flags) : 'silent';
			}
			push @timer_parts, '\'' . $label . '\' ' . $speech;
		}
		my $speech = 'No alarm sounds or timer chimes are stored yet.';
		if (@alarm_parts || @timer_parts) {
			$speech = 'Alarm sounds: ' . (@alarm_parts ? join(', ', @alarm_parts) : 'none set');
			$speech .= '. Timers: ' . join('; ', @timer_parts) if @timer_parts;
			$speech .= '.';
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'counts') {
		my $c = _guide_clock_counts($alarms, $timers, $reminders, $now);
		my $speech = 'Clock: ' . $c->{'alarms'} . ' alarm' . ($c->{'alarms'} == 1 ? '' : 's')
			. ' (' . $c->{'on'} . ' on, ' . $c->{'snoozed'} . ' snoozed), '
			. $c->{'running'} . ' running timer' . ($c->{'running'} == 1 ? '' : 's') . ', '
			. $c->{'reminders'} . ' running reminder' . ($c->{'reminders'} == 1 ? '' : 's') . ', '
			. $c->{'finished'} . ' finished.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'history') {
		my @pool = grep { _guide_clock_match($_, $q) } @history;
		return { ok => 1, speech => 'No finished timer' . (length $q ? ' matching ' . $q : '') . ' is kept.' }
			unless @pool;
		my @spoken = map { _guide_clock_history_line($_, $now) }
			@pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Finished timers (' . scalar(@pool) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@pool) - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'timers' || $mode eq 'reminders') {
		my $kindword = $mode eq 'reminders' ? 'reminder' : 'timer';
		my @pool = grep { _guide_clock_match($_, $q) }
			($mode eq 'reminders' ? @running_reminders : @running_timers);
		my $title = $mode eq 'reminders' ? 'Running reminders' : 'Running timers';
		my $filter = length $q ? ' matching ' . $q : '';
		return { ok => 1, speech => 'No ' . $kindword . $filter . ' is running.' } unless @pool;
		my @spoken = map { _guide_clock_timer_line($_, $now, $kindword) }
			@pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = $title . $filter . ' (' . scalar(@pool) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@pool) - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'remaining') {
		my @pool = grep { _guide_clock_match($_, $q) } (@running_timers, @running_reminders);
		my $filter = length $q ? ' matching ' . $q : '';
		return { ok => 1, speech => 'No timer' . $filter . ' is running.' } unless @pool;
		my @spoken = map {
			my $kindword = ($_->{'kind'} || '') eq 'notification' ? 'reminder' : 'timer';
			_guide_clock_timer_line($_, $now, $kindword)
		} @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Time left' . $filter . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@pool) - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'alarms') {
		my @pool = grep { _guide_clock_match($_, $q) } @{$alarms};
		my $filter = length $q ? ' matching ' . $q : '';
		return { ok => 1, speech => 'No alarm' . $filter . ' is set.' } unless @pool;
		my @spoken = map { _guide_clock_alarm_line($_, $format, $now) }
			@pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Alarms' . $filter . ' (' . scalar(@pool) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@pool) - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# status
	my $c = _guide_clock_counts($alarms, $timers, $reminders, $now);
	my $speech = 'Clock: ' . $c->{'alarms'} . ' alarm' . ($c->{'alarms'} == 1 ? '' : 's')
		. ' (' . $c->{'on'} . ' on), ' . $c->{'running'} . ' timer'
		. ($c->{'running'} == 1 ? '' : 's') . ' running, ' . $c->{'reminders'} . ' reminder'
		. ($c->{'reminders'} == 1 ? '' : 's') . ' running, ' . $c->{'finished'} . ' finished';
	$speech .= '; ' . $c->{'snoozed'} . ' snoozed' if $c->{'snoozed'};
	my ($next_alarm, $next_at);
	foreach my $alarm (@{$alarms}) {
		my $at = _guide_clock_next_at($alarm, $now);
		next unless $at > 0;
		if (!$next_at || $at < $next_at) {
			($next_at, $next_alarm) = ($at, $alarm);
		}
	}
	if ($next_alarm) {
		$speech .= '; next is \'' . _guide_clock_alarm_label($next_alarm) . '\' on ' . _guide_clock_when($next_at);
	}
	else {
		$speech .= '; no alarm is armed';
	}
	$speech .= '. ' . ($format eq '12' ? '12-hour' : '24-hour') . ' format, ' . _guide_clock_zone_text() . ' time zone.';
	return { ok => 1, speech => $speech };
}

1;
