package JawnOS::Stage::Runner;

# Stage's first runner: a scene in, a resolved mode and step results out.
#
# The runner is the only place that turns a stored scene into work. It merges the
# runtime request over the scene (room, mode, requested, music_query, machine,
# force, late_night), resolves the mode through the compiled table, and executes
# the scene's ordered steps. A run is written to the store so "what did I just
# do?" has an answer, newest first and capped.
#
# Step vocabulary in this slice:
#
#   music          the structured named-play relay; a refusal fails the step
#   mode/volume    the resolved values are recorded, but no device driver exists
#                  yet, so the step is ok with applied => 0 and skipped => 1
#   delay/noop     ok; a delay is clamped to 50 ms so a request is never held
#   anything else  unsupported, with the type named, and the run fails
#
# The policy gate is honoured before a music step runs: a blocked house (Silence
# or Mute) or a deferring call (late context) skips the play and says why. The
# resolver still returns ok for a blocked scene, which is the settled contract;
# the step records the skip instead of pretending the music played. `force` is
# carried into the result for the console, but it does not bypass the safety
# gate yet.
#
# The owning app's route remains the writer for every other store: a music step
# uses the same named-play path as the Guide, and a mode step only reports the
# values a receiver/engine driver will apply when that driver lands.

use strict;
use warnings;

use JawnOS::Stage::Mode ();
use JawnOS::Stage::Store ();

sub stage_run_scene {
	my ($c, $scene, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';

	my $started = _now();
	my $scene_def;
	if (ref $scene eq 'HASH') {
		$scene_def = $scene;
	}
	else {
		$scene = '' unless defined $scene && !ref $scene;
		$scene_def = JawnOS::Stage::Store::stage_scene_get($scene, $opts->{'room'});
	}

	unless (ref $scene_def eq 'HASH') {
		my $name = ref $scene ? '' : "$scene";
		return {
			ok    => 0,
			scene => $name,
			room  => _text($opts->{'room'}),
			mode  => undef,
			steps => [],
			error => length $name
				? "no scene named '$name'"
				: 'no scene was named',
		};
	}

	my $name = _text($scene_def->{'name'});
	my $room = length _text($opts->{'room'})
		? _text($opts->{'room'})
		: _text($scene_def->{'room'});
	my $mode = length _text($opts->{'mode'})
		? _text($opts->{'mode'})
		: (_text($scene_def->{'mode'}) || 'movie');
	my $requested = length _text($opts->{'requested'}) ? _text($opts->{'requested'}) : undef;
	my $late_night = _truthy($opts->{'late_night'});

	my $house_level = eval { &subs::sound_house_level() };
	$house_level = 'sound' unless defined $house_level && !ref $house_level && length $house_level;

	my $resolution = JawnOS::Stage::Mode::stage_mode_resolve({
		scene_mode  => $mode,
		requested   => $requested,
		house_level => $house_level,
		context     => { late_night => $late_night },
	});

	my (@steps, $music);
	my $ok = $resolution->{'ok'} ? 1 : 0;
	my $policy_stop = $resolution->{'blocked'} || $resolution->{'deferred'};

	# An unresolvable mode is a refused run, not a list of steps that might still
	# act. The record still says what was asked for.
	if ($resolution->{'ok'}) {
		my $scene_steps = ref $scene_def->{'steps'} eq 'ARRAY' ? $scene_def->{'steps'} : [];
		foreach my $step ( @{ $scene_steps } ) {
			my $result = _run_step($c, $step, $opts, $resolution, $policy_stop);
			push @steps, $result;
			$ok = 0 unless $result->{'ok'};
			$music = $result if ($result->{'type'} // '') eq 'music';
		}
	}

	my $result = {
		ok    => $ok ? 1 : 0,
		scene => $name,
		room  => $room,
		mode  => $resolution,
		steps => \@steps,
	};
	$result->{'music'} = $music if $music;
	my $force = _text($opts->{'force'});
	$result->{'force'} = $force if length $force;
	$result->{'error'} = $resolution->{'error'}
		if !$resolution->{'ok'} && length _text($resolution->{'error'});

	my $run = {
		scene    => $name,
		room     => $room,
		mode     => $resolution,
		steps    => \@steps,
		started  => $started,
		finished => _now(),
		ok       => $result->{'ok'},
	};
	$run->{'music'} = $music if $music;
	$run->{'requested'} = $requested if defined $requested;
	$run->{'force'} = $force if length $force;

	my $saved = eval { JawnOS::Stage::Store::stage_run_save($run) };
	$result->{'run'} = $run;
	$result->{'run_saved'} = (ref $saved eq 'HASH' && $saved->{'ok'}) ? 1 : 0;

	return $result;
}

sub _run_step {
	my ($c, $step, $opts, $resolution, $policy_stop) = @_;
	$step = {} unless ref $step eq 'HASH';
	my $type = lc _text($step->{'type'} // $step->{'do'} // '');
	$type = 'unknown' unless length $type;

	if ($type eq 'music') {
		return _music_step($c, $step, $opts, $resolution, $policy_stop);
	}
	if ($type eq 'mode' || $type eq 'volume') {
		my $values = ref $resolution->{'values'} eq 'HASH' ? { %{ $resolution->{'values'} } } : {};
		return {
			type    => $type,
			ok      => $resolution->{'ok'} ? 1 : 0,
			applied => 0,
			skipped => 1,
			mode    => $resolution->{'mode'},
			volume  => $resolution->{'volume'},
			values  => $values,
			reasons => ref $resolution->{'reasons'} eq 'ARRAY' ? [ @{ $resolution->{'reasons'} } ] : [],
			trace   => ref $resolution->{'trace'} eq 'ARRAY' ? [ @{ $resolution->{'trace'} } ] : [],
			blocked => $resolution->{'blocked'} ? 1 : 0,
			deferred => $resolution->{'deferred'} ? 1 : 0,
			speech  => 'the resolved mode is recorded; no device driver has applied it yet',
		};
	}
	if ($type eq 'delay') {
		my $ms = _number($step->{'ms'} // $step->{'delay_ms'} // $step->{'delay'} // 0);
		$ms = 0 if $ms < 0;
		# A request must not wait on a scene. The first cut records the wanted
		# delay and waits no more than 50 ms of it.
		my $waited = $ms > 50 ? 50 : $ms;
		select(undef, undef, undef, $waited / 1000) if $waited > 0;
		return {
			type    => 'delay',
			ok      => 1,
			applied => $waited > 0 ? 1 : 0,
			skipped => 0,
			ms      => $ms,
			waited  => $waited,
		};
	}
	if ($type eq 'noop') {
		return { type => 'noop', ok => 1, applied => 1, skipped => 0 };
	}

	return {
		type        => $type,
		ok          => 0,
		applied     => 0,
		skipped     => 0,
		unsupported => 1,
		error       => "unsupported step type '$type'",
	};
}

sub _music_step {
	my ($c, $step, $opts, $resolution, $policy_stop) = @_;
	my $query = _text($opts->{'music_query'});
	$query = _text($step->{'query'} // $step->{'music_query'}) unless length $query;
	$query = '' if $query eq '{music_query}';
	my $machine = _text($opts->{'machine'});
	$machine = _text($step->{'machine'}) unless length $machine;
	$machine = '' if $machine eq '{machine}';

	if ($policy_stop) {
		my $speech = $resolution->{'blocked'}
			? 'the house is blocking sound, so the music did not play'
			: 'a call is holding the sound, so the music did not play';
		return {
			type    => 'music',
			ok      => 1,
			applied => 0,
			skipped => 1,
			query   => $query,
			machine => $machine,
			blocked => $resolution->{'blocked'} ? 1 : 0,
			deferred => $resolution->{'deferred'} ? 1 : 0,
			speech  => $speech,
		};
	}

	my $reply = eval {
		&Manager::remote_command_execute($c, {
			action  => 'play_music',
			query   => $query,
			machine => $machine,
			shuffle => ($step->{'shuffle'} ? 1 : 0),
			add     => ($step->{'add'} ? 1 : 0),
		}, { structured => 1 });
	};

	my ($ok, $speech, %extra);
	if (ref $reply eq 'HASH') {
		$ok = $reply->{'ok'} ? 1 : 0;
		$speech = _text($reply->{'speech'} // $reply->{'error'} // '');
		$extra{'machine'} = $reply->{'machine'} if length _text($reply->{'machine'});
		$extra{'target'} = $reply->{'target'} if length _text($reply->{'target'});
		$extra{'path'} = $reply->{'path'} if length _text($reply->{'path'});
		$extra{'title'} = $reply->{'title'} if length _text($reply->{'title'});
		$extra{'count'} = 0 + ($reply->{'count'} // 0) if defined $reply->{'count'};
	}
	elsif (defined $reply) {
		$speech = _text($reply);
		# A local play has no structured result. Its one known miss is a
		# failure, not a speech that happened to be printed.
		$ok = length $speech && $speech !~ /\A\s*found nothing to play\b/i ? 1 : 0;
	}
	else {
		$ok = 0;
		$speech = 'the music could not be played';
	}

	return {
		type    => 'music',
		ok      => $ok,
		applied => $ok ? 1 : 0,
		skipped => 0,
		query   => $query,
		machine => $machine,
		speech  => $speech,
		%extra,
	};
}

sub _now {
	my $now = eval { &subs::rightNow() };
	return defined $now && $now =~ /^\d+$/ ? $now + 0 : time;
}

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _truthy {
	my ($value) = @_;
	$value = _text($value);
	return ($value =~ /^(?:1|yes|on|true)$/i) ? 1 : 0;
}

sub _number {
	my ($value) = @_;
	return 0 unless defined $value && !ref $value;
	return 0 unless "$value" =~ /^\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)\s*$/;
	return 0 + $value;
}

1;
