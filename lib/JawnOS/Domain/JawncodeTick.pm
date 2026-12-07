package subs;

# The scheduler entry point for jawncode definitions. The closed term VM in
# JawncodeVm.pm decides whether an item is due; this file is the impure layer
# around it: it reads the active definitions, derives the house's wall clock,
# claims the occurrence in a synced setting, and runs the definition through the
# same executor a person's request uses. Nothing here starts a timer or a loop;
# a caller asks for one tick. The cadence wrapper at the end is what the slow
# loop calls: opt-in, dispatcher-only, lock-guarded.
#
# The stored `last_run` is a synced setting (`__president/jawncode_last_run`,
# JSON name -> epoch ms). A tick claims a due item by writing `now` before it
# executes, so a second tick on this machine reads the claim and skips it. Two
# machines can still race: a peer's claim arrives only after the settings sync,
# so both may fire the same occurrence. That window is documented in
# docs/jawncode.md and is the reason a definition's steps should be idempotent.
#
# A missed occurrence is not replayed. The VM's current occurrence is today's
# time (or the latest interval boundary); when the machine has been off since
# yesterday, today's item fires once and yesterday's is gone.
use strict;
use warnings;

use POSIX ();
use Time::Local ();
use Mojo::JSON qw(decode_json encode_json);

# The tick is loaded lazily, but tests replace collaborators with
# `local *subs::name` and expect the real module to already be loaded: a module
# loaded afterwards installs its own sub over the mock (t/636 says this too).
# The rollup the tick now runs reaches the settings, clock and render layers, so
# load them with this module rather than on the first tick. A bare `perl -c` has
# no Loader to ask, hence the eval.
eval {
	&subs::preload($_) for qw(
		setting_grabber setting_setter misc_setting
		rightNow device_setter signatorial_designer
		clock_zone_house clock_zone_adopt
	);
};

my $LAST_RUN_APP     = '__president';
my $LAST_RUN_SETTING = 'jawncode_last_run';

sub _jawncode_tick_number {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $v;
}

# The house's wall clock at $now: minute-of-day, weekday (0 Sunday), local date
# and the zone's offset from UTC in seconds. The offset is what makes a daily or
# weekday `at` a local time; the VM is UTC by default. DST is read once, at
# $now, so an item inside an hour of a transition may fire on the other side of
# it. That is acceptable for a once-a-minute scheduler and is why the tick
# stores the moment it ran rather than replaying an hour.
sub _jawncode_tick_clock {
	my ($now, $zone) = @_;
	$now = &_jawncode_tick_number($now);
	return undef unless defined $now;
	$zone = &subs::clock_zone_house() unless defined $zone && length $zone;
	my $restore = &subs::clock_zone_adopt($zone);
	my @t = localtime(int($now / 1000));
	my ($minute, $weekday, $date, $offset);
	if (@t) {
		$minute  = $t[2] * 60 + $t[1];
		$weekday = $t[6];
		$date    = sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
		my $z = eval { POSIX::strftime('%z', @t) } // '';
		if ($z =~ /^([+-])(\d{2}):?(\d{2})$/) {
			$offset = ($1 eq '-' ? -1 : 1) * ($2 * 3600 + $3 * 60);
		}
		else {
			my $local = eval { Time::Local::timelocal(@t[0 .. 5]) };
			$offset = (defined $local ? $local : int($now / 1000)) - int($now / 1000);
		}
	}
	$restore->() if ref $restore eq 'CODE';
	return undef unless defined $minute;
	return {
		minute  => $minute,
		weekday => $weekday,
		date    => $date,
		offset  => defined $offset ? $offset : 0,
		zone    => $zone,
	};
}

# The record a definition carries its clauses on: the program, or the single
# capability. A supporting capability in a program is not itself an item.
sub _jawncode_tick_record {
	my ($compiled) = @_;
	return undef unless ref $compiled eq 'HASH';
	my $kind = $compiled->{'kind'} // '';
	return $compiled->{'program'} if $kind eq 'program' && ref $compiled->{'program'} eq 'HASH';
	return $compiled->{'capability'} if $kind eq 'capability' && ref $compiled->{'capability'} eq 'HASH';
	return undef;
}

# A schedule the VM can read. The compiler refuses these shapes, so a hand-built
# or an old record is the only way one reaches here; it is skipped, never fired.
sub _jawncode_tick_schedule_ok {
	my ($schedule) = @_;
	return 0 unless ref $schedule eq 'HASH';
	my $kind = $schedule->{'kind'} // '';
	if ($kind eq 'daily' || $kind eq 'weekday') {
		my $at = &_jawncode_tick_number($schedule->{'at'});
		return defined $at && $at >= 0 && $at < 1440 ? 1 : 0;
	}
	if ($kind eq 'interval') {
		my $ms = &_jawncode_tick_number($schedule->{'ms'});
		return defined $ms && $ms > 0 ? 1 : 0;
	}
	if ($kind eq 'once') {
		return defined &_jawncode_tick_number($schedule->{'at'}) ? 1 : 0;
	}
	return 0;
}

# The required slots a tick has no argument for. A capability with a required
# slot cannot run from a schedule; the executor would ask for the argument, but
# there is nobody to answer, so the tick reports it instead of running it.
sub _jawncode_tick_missing_slots {
	my ($compiled) = @_;
	my @missing;
	return @missing unless ref $compiled eq 'HASH';
	my $kind = $compiled->{'kind'} // '';
	if ($kind eq 'capability') {
		my $cap = $compiled->{'capability'};
		my $slots = ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
		foreach my $name (sort keys %{$slots}) {
			my $spec = ref $slots->{$name} eq 'HASH' ? $slots->{$name} : {};
			push @missing, $name if $spec->{'required'};
		}
	}
	elsif ($kind eq 'program') {
		my %caps = map { ($_->{'name'} // '') => $_ }
			grep { ref $_ eq 'HASH' } @{ $compiled->{'capabilities'} || [] };
		foreach my $step (@{ $compiled->{'program'}{'steps'} || [] }) {
			next unless ref $step eq 'HASH';
			my $cap = $caps{ $step->{'capability'} // '' };
			next unless ref $cap eq 'HASH';
			my $slots = ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
			my $args = ref $step->{'args'} eq 'HASH' ? $step->{'args'} : {};
			foreach my $name (sort keys %{$slots}) {
				my $spec = ref $slots->{$name} eq 'HASH' ? $slots->{$name} : {};
				push @missing, $name if $spec->{'required'} && !exists $args->{$name};
			}
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @missing;
}

sub _jawncode_tick_last_run {
	my $raw = eval {
		&subs::setting_grabber({
			app => $LAST_RUN_APP, setting => $LAST_RUN_SETTING, device => 'all',
		});
	};
	my $list = defined $raw && length $raw ? eval { decode_json($raw) } : {};
	$list = {} unless ref $list eq 'HASH';
	my %last;
	foreach my $name (keys %{$list}) {
		next unless defined $name && $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		my $v = &_jawncode_tick_number($list->{$name});
		$last{$name} = $v if defined $v;
	}
	return \%last;
}

sub _jawncode_tick_save_last {
	my ($last) = @_;
	my %keep = map {
		$_ => 0 + $last->{$_}
	} grep { defined $last->{$_} } keys %{ $last || {} };
	my $json = eval { encode_json(\%keep) } // '{}';
	my $r = eval {
		&subs::setting_setter({
			app => $LAST_RUN_APP, setting => $LAST_RUN_SETTING,
			device => 'all', value => $json,
		});
	};
	return defined $r ? 1 : 0;
}

# One scheduler tick. Options:
#   now        epoch ms (default subs::rightNow())
#   place      the context's place, for a `place` condition
#   app_state  the context's settings, for a `setting` condition
#   zone       a zone name; default subs::clock_zone_house()
#   c          a controller the caller already has; default controller_builder()
#
# Returns { ok, now, fired, skipped, errors }. `fired` holds each item the tick
# attempted (ok says whether it ran), `skipped` holds each item it did not
# attempt with a reason, and `errors` names the items that need attention.
# ok is false when errors is non-empty.
sub jawncode_vm_tick {
	my (%opts) = @_;
	my $now = &_jawncode_tick_number($opts{'now'});
	$now = &subs::rightNow() unless defined $now;
	my $place = defined $opts{'place'} && !ref $opts{'place'} ? $opts{'place'} : undef;
	my $app_state = ref $opts{'app_state'} eq 'HASH' ? $opts{'app_state'} : {};
	my $zone = defined $opts{'zone'} && !ref $opts{'zone'} && length $opts{'zone'} ? $opts{'zone'} : undef;
	my $result = { ok => 1, now => $now, fired => [], skipped => [], errors => [] };

	my $clock = &_jawncode_tick_clock($now, $zone);
	unless ($clock) {
		push @{ $result->{'errors'} }, { name => '', error => 'clock_unavailable' };
		$result->{'ok'} = 0;
		return $result;
	}
	$result->{'zone'} = $clock->{'zone'};
	my $context = {
		now             => $now,
		minute          => $clock->{'minute'},
		weekday         => $clock->{'weekday'},
		date            => $clock->{'date'},
		place           => $place,
		app_state       => $app_state,
		schedule_offset => $clock->{'offset'},
	};

	my $defs = eval { &subs::agent_tool_active_definitions() };
	unless (ref $defs eq 'ARRAY') {
		$defs = [];
		push @{ $result->{'errors'} }, { name => '', error => 'definitions_unavailable' };
	}
	my $last = &_jawncode_tick_last_run();

	my @items;
	foreach my $def (@{$defs}) {
		next unless ref $def eq 'HASH';
		my $name = $def->{'name'} // '';
		next unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		my $compiled = $def->{'compiled'};
		my $record = &_jawncode_tick_record($compiled);
		my $schedule = ref $record eq 'HASH' ? $record->{'schedule'} : undef;
		if (ref $schedule ne 'HASH') {
			push @{ $result->{'skipped'} }, { name => $name, reason => 'no_schedule' };
			next;
		}
		if (!&_jawncode_tick_schedule_ok($schedule)) {
			push @{ $result->{'skipped'} }, { name => $name, reason => 'bad_schedule' };
			push @{ $result->{'errors'} }, { name => $name, error => 'bad_schedule' };
			next;
		}
		my @missing = &_jawncode_tick_missing_slots($compiled);
		if (@missing) {
			my $why = 'missing_slot:' . join(',', @missing);
			push @{ $result->{'skipped'} }, { name => $name, reason => $why };
			push @{ $result->{'errors'} }, { name => $name, error => $why };
			next;
		}
		push @items, {
			name => $name, def => $def, record => $record,
			schedule => $schedule, compiled => $compiled,
		};
	}
	@items = sort { $a->{'name'} cmp $b->{'name'} } @items;

	# The VM decides due per item: conditions, the current occurrence, and this
	# item's own last run. The context is copied because last_run is per item.
	my @due;
	foreach my $item (@items) {
		my %ctx = %{$context};
		$ctx{'last_run'} = $last->{ $item->{'name'} }
			if defined $last->{ $item->{'name'} };
		if (&subs::jawncode_vm_due($item->{'record'}, \%ctx)) {
			push @due, $item;
		}
		else {
			push @{ $result->{'skipped'} }, { name => $item->{'name'}, reason => 'not_due' };
		}
	}
	$result->{'ok'} = 0 if @{ $result->{'errors'} };
	return $result unless @due;

	unless (defined &Manager::guide_verb_execute) {
		eval { require 'JawnOS/Manager/Part29.pm'; 1 };
	}
	my $c = $opts{'c'};
	$c = &subs::controller_builder() unless $c;

	foreach my $item (@due) {
		my $name = $item->{'name'};
		my $prev = $last->{$name};
		# Claim before running. If the claim cannot be written, do not run: a
		# second tick must not be able to fire it either.
		$last->{$name} = $now;
		unless (&_jawncode_tick_save_last($last)) {
			if (defined $prev) { $last->{$name} = $prev } else { delete $last->{$name} }
			push @{ $result->{'skipped'} }, { name => $name, reason => 'claim_failed' };
			push @{ $result->{'errors'} }, { name => $name, error => 'claim_failed' };
			next;
		}

		my $r = eval {
			&Manager::guide_verb_execute($c, { action => $name }, { resume => 1 });
		};
		my ($ok, $speech, $error) = (0, '', '');
		if (!defined $r) {
			$error = 'executor_died';
		}
		elsif (ref $r eq 'HASH') {
			$ok = $r->{'ok'} ? 1 : 0;
			$speech = defined $r->{'speech'} && !ref $r->{'speech'} ? $r->{'speech'} : '';
			$error = $r->{'error'} // '';
			$error = 'execution_failed' if !$ok && !length $error;
		}
		else {
			$ok = 1;
			$speech = "$r";
		}

		if ($ok) {
			push @{ $result->{'fired'} }, { name => $name, ok => 1, speech => $speech };
			next;
		}

		# Nothing completed (a gate refusal, a missing unlock, or the first step
		# failed): release the claim so a corrected item can run on the next
		# tick. A partially completed list keeps the claim, so its finished
		# steps are not applied twice.
		my $completed = ref $r eq 'HASH' && ref $r->{'steps_done'} eq 'ARRAY'
			&& scalar @{ $r->{'steps_done'} };
		unless ($completed) {
			if (defined $prev) { $last->{$name} = $prev } else { delete $last->{$name} }
			&_jawncode_tick_save_last($last);
		}
		push @{ $result->{'fired'} }, { name => $name, ok => 0, error => $error };
		push @{ $result->{'errors'} }, { name => $name, error => $error };
	}

	$result->{'ok'} = 0 if @{ $result->{'errors'} };
	return $result;
}

# ---- the opt-in cadence ---------------------------------------------------
# The tick above is one request. This wrapper is what the slow loop calls: it is
# off by default, only the house dispatcher runs it, and a minion lock keeps two
# slow loops (or a manual run) from overlapping. The per-item `last_run` claim
# inside jawncode_vm_tick is what stops an occurrence firing twice; this last
# marker only spaces the checks.
my $TICK_APP     = '__president';
my $TICK_ENABLED = 'jawncode_tick_enabled';
my $TICK_CADENCE = 'jawncode_tick_cadence';
my $TICK_LAST    = 'jawncode_tick_last';

sub jawncode_tick_enabled {
	my $v = &subs::setting_grabber({ app => $TICK_APP, setting => $TICK_ENABLED });
	return 0 unless defined $v && length $v;
	return 1 if $v =~ /^(?:1|on|yes|true|enabled)$/i;
	return 0;
}

sub jawncode_tick_cadence {
	my $c = &subs::setting_grabber({ app => $TICK_APP, setting => $TICK_CADENCE });
	return $c if defined $c && grep { $_ eq $c } qw/1m 5m 15m 30m 60m/;
	return 'off';
}

sub jawncode_tick_interval {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 60_000 if $cadence eq '1m';
	return 5 * 60_000 if $cadence eq '5m';
	return 15 * 60_000 if $cadence eq '15m';
	return 30 * 60_000 if $cadence eq '30m';
	return 60 * 60_000 if $cadence eq '60m';
	return 0;
}

sub jawncode_tick_last {
	my $raw = eval { &subs::setting_grabber({ app => $TICK_APP, setting => $TICK_LAST }) };
	return &_jawncode_tick_number($raw) // 0;
}

sub jawncode_tick_next {
	return 0 unless &jawncode_tick_enabled();
	my $interval = &jawncode_tick_interval(&jawncode_tick_cadence());
	return 0 unless $interval;
	my $last = &jawncode_tick_last();
	return $last ? $last + $interval : 0;
}

sub jawncode_tick_due {
	return 0 unless &jawncode_tick_enabled();
	my $interval = &jawncode_tick_interval(&jawncode_tick_cadence());
	return 0 unless $interval;
	my $last = &jawncode_tick_last();
	return 1 unless $last;
	return &subs::rightNow() >= $last + $interval ? 1 : 0;
}

sub _jawncode_tick_mark_last {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $now;
	eval {
		&subs::setting_setter({
			app => $TICK_APP, setting => $TICK_LAST,
			device => 'all', value => 0 + $now,
		});
	};
	return 1;
}

# The ground a cadence check is at, from the reader the clothesline already
# uses: the last two days of fixes vote, and a fix within a kilometre of the
# house plate is home; anything else is away. With no fix and no plate the place
# is unknown, which is not home - a `(place :home)` item waits rather than firing
# on a guess. The reader answers from the database, so it is only called when a
# definition actually names `place`.
sub _jawncode_tick_place {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $now;
	my $place = eval { &subs::clothesline_current_place($now) };
	return undef unless ref $place eq 'HASH';
	return $place->{'home'} ? 'home' : 'away';
}

# What the active definitions ask the cadence for: `place` only when a compiled
# `when` names it, and exactly the app settings a `setting` condition names,
# keyed "app/setting" - the flat shape JawncodeVm::_vm_setting_on reads. A
# definition that needs neither causes no database read at all.
sub jawncode_tick_context {
	my ($now, $defs) = @_;
	$defs = eval { &subs::agent_tool_active_definitions() } unless ref $defs eq 'ARRAY';
	$defs = [] unless ref $defs eq 'ARRAY';
	my (%state, $want_place);
	foreach my $def (@{$defs}) {
		next unless ref $def eq 'HASH';
		my $record = &_jawncode_tick_record($def->{'compiled'});
		next unless ref $record eq 'HASH';
		my $when = $record->{'when'};
		next unless ref $when eq 'HASH' && ref $when->{'all'} eq 'ARRAY';
		foreach my $c (@{ $when->{'all'} }) {
			next unless ref $c eq 'HASH';
			my $kind = $c->{'kind'} // '';
			if ($kind eq 'place') {
				$want_place = 1;
				next;
			}
			next unless $kind eq 'setting';
			my ($app, $setting) = ($c->{'app'}, $c->{'setting'});
			next unless defined $app && !ref $app && length $app
				&& defined $setting && !ref $setting && length $setting;
			my $key = $app . '/' . $setting;
			next if exists $state{$key};
			my $v = eval { &subs::setting_grabber({ app => $app, setting => $setting }) };
			$state{$key} = $v if defined $v && !ref $v;
		}
	}
	return {
		place     => $want_place ? &_jawncode_tick_place($now) : undef,
		app_state => \%state,
	};
}

# One cadence tick. The house dispatcher is the only machine that runs it, so a
# mesh does not fire every item once per machine. The lock is a guard against a
# hung tick, not a cooldown; it is released as soon as the run ends.
sub jawncode_tick_run {
	my (%opts) = @_;
	$opts{'now'} = &subs::rightNow() unless defined $opts{'now'};
	return 0 unless &jawncode_tick_due();
	return 0 unless &subs::ai_house_dispatcher() eq &subs::ai_house_me();
	my $minion = eval { &subs::minion_grabber() };
	return 0 unless $minion && $minion->lock('jawncode_tick_run', 120);
	# The daily appointment rollup rides this tick: the scheduler is already the
	# one machine that runs it, and a two-day house-zone refresh at the tick's
	# cadence keeps appointments_daily current without a second loop. It is a
	# derived read model, so a failure is logged and the tick carries on. Only
	# when the tick already has the house database open - a unit test with every
	# reader stubbed has nothing to aggregate and must not open one.
	if (ref $gb::database_holder eq 'HASH' && $gb::database_holder->{'db'}) {
		my $rollup = eval { &subs::rollup_refresh(days => 2, now => $opts{'now'}) };
		unless (ref $rollup eq 'HASH' && $rollup->{'ok'}) {
			my $why = $@ || (ref $rollup eq 'HASH' ? ($rollup->{'error'} // 'unknown error') : 'no result');
			$why =~ s/\s+/ /g;
			eval { $subs::log->error('rollup refresh failed: ' . $why) } if $subs::log;
		}
	}
	# The conditions get what the active definitions actually name; a caller may
	# still supply either (a manual run with a known place, a test).
	my $context = &jawncode_tick_context($opts{'now'});
	$opts{'place'} = $context->{'place'} unless defined $opts{'place'};
	$opts{'app_state'} = $context->{'app_state'} unless defined $opts{'app_state'};
	my $result = eval { &jawncode_vm_tick(%opts) };
	&_jawncode_tick_mark_last($result && ref $result eq 'HASH' ? $result->{'now'} : $opts{'now'});
	eval { $minion->unlock('jawncode_tick_run') };
	return $result && ref $result eq 'HASH' && $result->{'ok'} ? 1 : 0;
}

# SQLite's own statistics refresh. The planner reads those statistics, so one
# run a day is enough; the marker lives in a synced setting beside the tick's
# own. It is a lexical, not a named sub, so the domain loader map (and t/91)
# needs no entry for it.
my $DB_OPTIMIZE_APP      = '__president';
my $DB_OPTIMIZE_SETTING  = 'db_optimize_last';
my $DB_OPTIMIZE_INTERVAL = 24 * 60 * 60_000;

my $db_optimize_maybe = sub {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $now;
	$now = &_jawncode_tick_number($now);
	return 0 unless defined $now;
	my $last = &_jawncode_tick_number(
		eval { &subs::setting_grabber({ app => $DB_OPTIMIZE_APP, setting => $DB_OPTIMIZE_SETTING }) }
	);
	return 0 if defined $last && ($now - $last) < $DB_OPTIMIZE_INTERVAL;
	# Nothing to optimize without a connection. A unit test that stubs every
	# reader has no holder and must not open one.
	return 0 unless ref $gb::database_holder eq 'HASH' && $gb::database_holder->{'db'};
	my ($ok, $why) = (0, undef);
	my $ran = eval {
		my $res = &subs::db_query('PRAGMA optimize;');
		$ok = defined $res ? 1 : 0;
		$why = 'no result' unless $ok;
		1;
	};
	unless ($ran) {
		$ok = 0;
		$why = $@ || 'unknown error';
	}
	if ($ok) {
		eval {
			&subs::setting_setter({
				app => $DB_OPTIMIZE_APP, setting => $DB_OPTIMIZE_SETTING,
				device => 'all', value => 0 + $now,
			});
		};
		return 1;
	}
	$why = 'unknown error' unless defined $why && length $why;
	$why =~ s/\s+/ /g;
	eval { $subs::log->error('db optimize failed: ' . $why) } if $subs::log;
	return 0;
};

sub jawncode_tick_tick {
	# The daily statistics refresh rides this tick before the due check, so it
	# happens even when jawncode scheduling is off. It is eval'd and never fails
	# the tick: a locked or missing database only logs, and the next tick retries.
	eval { $db_optimize_maybe->(); 1 };
	return 0 unless &jawncode_tick_due();
	return &jawncode_tick_run();
}

1;
