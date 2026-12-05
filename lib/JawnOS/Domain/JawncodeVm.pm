package subs;

# Jawncode VM: the closed term VM for conditions and schedules. Every function
# here is pure: it reads a compiled IR and a caller-supplied context, never a
# clock, the database, a setting or the source, and never eval's. Time is
# milliseconds since the Unix epoch; calendar arithmetic is UTC. A caller that
# wants the house's zone passes `minute`, `weekday` and `date` for conditions,
# and `schedule_offset` (seconds local minus UTC) for a daily/weekday `at`.
#
# The compiler (CapabilityLang.pm) refuses an unknown or malformed condition or
# schedule before it can reach this file, so the VM only ever sees the closed
# vocabulary:
#
#   when     => { all => [ { kind => 'time'|'days'|'date'|'place'|'setting', ... } ] }
#   schedule => { kind => 'daily'|'weekday'|'interval'|'once', ... }
use strict;
use warnings;

sub _vm_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $v;
}

# The clock the conditions read. `now` is required for the time/date predicates;
# place and setting need only the context. A supplied `minute`, `weekday` or
# `date` overrides the UTC reading, which is how a caller applies the house zone.
sub _vm_clock {
	my ($context) = @_;
	$context = {} unless ref $context eq 'HASH';
	my $now = &_vm_num($context->{now});
	return {} unless defined $now;
	my $sec = int($now / 1000);
	my @t = gmtime($sec);
	my $minute = $t[2] * 60 + $t[1];
	$minute = 0 + $context->{minute}
		if defined $context->{minute} && !ref $context->{minute}
		&& $context->{minute} =~ /^\d+$/ && $context->{minute} < 1440;
	my $weekday = defined $context->{weekday} && !ref $context->{weekday}
		&& $context->{weekday} =~ /^\d+$/ ? 0 + $context->{weekday} : $t[6];
	my $date = defined $context->{date} && !ref $context->{date}
		? $context->{date}
		: sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
	return { now => $now, sec => $sec, minute => $minute, weekday => $weekday, date => $date };
}

# True when the context's app setting is on.
sub _vm_setting_on {
	my ($context, $app, $setting) = @_;
	return 0 unless defined $app && !ref $app && length $app
		&& defined $setting && !ref $setting && length $setting;
	my $state = ref $context->{app_state} eq 'HASH' ? $context->{app_state} : {};
	my $key = ($app // '') . '/' . ($setting // '');
	my $v;
	if (exists $state->{$key}) { $v = $state->{$key}; }
	elsif (ref $state->{$app} eq 'HASH') { $v = $state->{$app}{$setting}; }
	return 0 unless defined $v;
	return 0 if ref $v;
	return 0 unless $v;
	return 0 if $v =~ /^(?:0|no|off|false|disabled)$/i;
	return 1;
}

# One predicate. An unknown kind is false, never a fatal: the compiler already
# refused it, and a hand-built record must not be able to widen the vocabulary.
sub _vm_condition {
	my ($c, $context, $clock) = @_;
	return 0 unless ref $c eq 'HASH';
	my $kind = $c->{kind} // '';
	if ($kind eq 'time') {
		return 0 unless defined $clock->{minute};
		my $from = &_vm_num($c->{from});
		my $to = &_vm_num($c->{to});
		return 0 unless defined $from && defined $to;
		my $m = $clock->{minute};
		return $from <= $to ? ($m >= $from && $m < $to ? 1 : 0)
			: ($m >= $from || $m < $to ? 1 : 0);
	}
	if ($kind eq 'days') {
		return 0 unless defined $clock->{weekday} && ref $c->{days} eq 'ARRAY';
		my $wd = $clock->{weekday};
		return scalar(grep { $_ == $wd } @{ $c->{days} }) ? 1 : 0;
	}
	if ($kind eq 'date') {
		return 0 unless defined $clock->{date} && defined $c->{date};
		return $clock->{date} eq $c->{date} ? 1 : 0;
	}
	if ($kind eq 'place') {
		my $p = $context->{place};
		return 0 unless defined $p && !ref $p;
		return lc($p) eq ($c->{place} // '') ? 1 : 0;
	}
	if ($kind eq 'setting') {
		my $on = &_vm_setting_on($context, $c->{app}, $c->{setting});
		return (($c->{on} ? 1 : 0) == $on) ? 1 : 0;
	}
	return 0;
}

# True when every condition holds (an empty or absent `when` is unconditional).
sub jawncode_vm_condition_ok {
	my ($when, $context) = @_;
	return 1 unless defined $when;
	return 0 unless ref $when eq 'HASH' && ref $when->{all} eq 'ARRAY';
	$context = {} unless ref $context eq 'HASH';
	my $clock = &_vm_clock($context);
	foreach my $c (@{ $when->{all} }) {
		return 0 unless &_vm_condition($c, $context, $clock);
	}
	return 1;
}

# The next instant strictly after $now (epoch ms), or undef for a completed
# one-off. An interval is anchored at the Unix epoch, so it is stateless. A
# context `schedule_offset` (seconds local minus UTC) makes a daily/weekday `at`
# a local wall time; without it the arithmetic stays UTC.
sub jawncode_vm_schedule_next {
	my ($schedule, $now, $context) = @_;
	$now = &_vm_num($now);
	return undef unless defined $now && ref $schedule eq 'HASH';
	my $off = ref $context eq 'HASH' ? &_vm_num($context->{schedule_offset}) : undef;
	$off = 0 unless defined $off;
	my $kind = $schedule->{kind} // '';
	if ($kind eq 'daily' || $kind eq 'weekday') {
		my $at = &_vm_num($schedule->{at});
		return undef unless defined $at && $at >= 0 && $at < 1440;
		my $today = int((int($now / 1000) + $off) / 86400);
		my $span = $kind eq 'weekday' ? 7 : 1;
		for my $i (0 .. $span) {
			my $day = $today + $i;
			if ($kind eq 'weekday') {
				my $wd = (gmtime($day * 86400))[6];
				next if $wd == 0 || $wd == 6;
			}
			my $cand = ($day * 86400 + $at * 60 - $off) * 1000;
			return $cand if $cand > $now;
		}
		return undef;
	}
	if ($kind eq 'interval') {
		my $ms = &_vm_num($schedule->{ms});
		return undef unless defined $ms && $ms > 0;
		return (int($now / $ms) + 1) * $ms;
	}
	if ($kind eq 'once') {
		my $at = &_vm_num($schedule->{at});
		return defined $at && $at > $now ? $at : undef;
	}
	return undef;
}

# The occurrence that is due now: today's time once it has passed. A weekday
# schedule has no occurrence on a weekend, so it is not due then; the next one is
# Monday. An interval's latest boundary and a one-off's instant are absolute.
sub _vm_latest {
	my ($schedule, $now, $context) = @_;
	return undef unless ref $schedule eq 'HASH';
	my $off = ref $context eq 'HASH' ? &_vm_num($context->{schedule_offset}) : undef;
	$off = 0 unless defined $off;
	my $kind = $schedule->{kind} // '';
	if ($kind eq 'daily' || $kind eq 'weekday') {
		my $at = &_vm_num($schedule->{at});
		return undef unless defined $at && $at >= 0 && $at < 1440;
		my $today = int((int($now / 1000) + $off) / 86400);
		if ($kind eq 'weekday') {
			my $wd = (gmtime($today * 86400))[6];
			return undef if $wd == 0 || $wd == 6;
		}
		my $cand = ($today * 86400 + $at * 60 - $off) * 1000;
		return $cand <= $now ? $cand : undef;
	}
	if ($kind eq 'interval') {
		my $ms = &_vm_num($schedule->{ms});
		return undef unless defined $ms && $ms > 0;
		return int($now / $ms) * $ms;
	}
	if ($kind eq 'once') {
		my $at = &_vm_num($schedule->{at});
		return defined $at && $at <= $now ? $at : undef;
	}
	return undef;
}

# Due: the condition holds, the record has a schedule, its current occurrence
# has arrived, and that occurrence has not already run. Without
# `context->{last_run}` a daily/weekday/one-off is due from its time until the
# period ends, and an interval is due at every check - a scheduler is expected
# to supply last_run.
sub jawncode_vm_due {
	my ($ir, $context) = @_;
	return 0 unless ref $ir eq 'HASH';
	return 0 unless ref $ir->{schedule} eq 'HASH';
	$context = {} unless ref $context eq 'HASH';
	return 0 unless &jawncode_vm_condition_ok($ir->{when}, $context);
	my $now = &_vm_num($context->{now});
	return 0 unless defined $now;
	my $latest = &_vm_latest($ir->{schedule}, $now, $context);
	return 0 unless defined $latest;
	my $last = &_vm_num($context->{last_run});
	return 0 if defined $last && $last >= $latest;
	return 1;
}

# Most specific schedule first: one-off, then a day/weekday time, then an
# interval.
sub _vm_kind_rank {
	my ($schedule) = @_;
	my $kind = ref $schedule eq 'HASH' ? ($schedule->{kind} // '') : '';
	return 0 if $kind eq 'once';
	return 1 if $kind eq 'daily' || $kind eq 'weekday';
	return 2 if $kind eq 'interval';
	return 3;
}

# The due names, newest and most-specific first: latest occurrence descending,
# then more condition predicates, then schedule kind, then name. Deterministic.
sub jawncode_vm_plan {
	my ($irs, $context) = @_;
	return [] unless ref $irs eq 'ARRAY';
	$context = {} unless ref $context eq 'HASH';
	my @rows;
	foreach my $ir (@$irs) {
		next unless ref $ir eq 'HASH';
		my $name = $ir->{name} // '';
		next unless length $name;
		next unless &jawncode_vm_due($ir, $context);
		my $latest = &_vm_latest($ir->{schedule}, &_vm_num($context->{now}), $context);
		my $conds = ref $ir->{when} eq 'HASH' && ref $ir->{when}{all} eq 'ARRAY'
			? scalar @{ $ir->{when}{all} } : 0;
		push @rows, {
			name   => $name,
			latest => defined $latest ? $latest : 0,
			conds  => $conds,
			rank   => &_vm_kind_rank($ir->{schedule}),
		};
	}
	@rows = sort {
		$b->{latest} <=> $a->{latest}
			|| $b->{conds} <=> $a->{conds}
			|| $a->{rank} <=> $b->{rank}
			|| $a->{name} cmp $b->{name}
	} @rows;
	return [ map { $_->{name} } @rows ];
}

1;
