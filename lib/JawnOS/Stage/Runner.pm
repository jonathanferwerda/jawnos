package JawnOS::Stage::Runner;

# Stage's first runner: a scene in, a resolved mode and step results out.
#
# The runner is the only place that turns a stored scene into work. It merges the
# runtime request over the scene (room, mode, requested, music_query, machine,
# force, late_night), reads the live facts (JawnOS::Stage::Facts), resolves the
# mode through the compiled table plus the stored catalogue, and executes the
# scene's ordered steps. A run is written to the store so "what did I just do?"
# has an answer, newest first and capped.
#
# Step vocabulary in this slice:
#
#   music          the structured named-play relay; a refusal fails the step
#   mixer          one fader of the house mix: a patch source trim or insert,
#                  a patch route gain/pan, a house channel volume/mute, or an
#                  app level, written through the same routes the Sound app
#                  uses (the engine's patch params, sound_apps_set). A running
#                  engine's refusal is a named skip, never an applied change;
#                  a step that names no such target fails with its reason.
#   mode/volume    the resolved values are recorded (applied => 0, skipped => 1
#                  until a receiver/engine driver exists)
#   device/ir/pin/light  handed to JawnOS::Stage::Driver::stage_apply_step when that
#                  module is present and the policy gate is open; skipped when the
#                  scene is blocked or deferred; unsupported otherwise
#   delay/noop     ok; a delay is clamped to 50 ms so a request is never held
#   anything else  unsupported, with the type named, and the run fails
#
# Every step also gets a `resolved` record: its `{param}` placeholders filled
# from the runtime opts and scene params, its resolved `{volume}`/`{mode}`
# applied, and the reasons/trace chain that answers "why is it 25?". The run
# record carries the same material under the top-level `resolved` key.
#
# The policy gate is honoured before a music or device step runs: a blocked house
# (Silence, Mute or an alarm) or a deferring call skips the play/device action and
# says why. The resolver still returns ok for a blocked scene, which is the
# settled contract; the step records the skip instead of pretending the action
# happened. `force` is carried into the result for the console, but it does not
# bypass the safety gate yet.
#
# The owning app's route remains the writer for every other store: a music step
# uses the same named-play path as the Guide, and a device step is applied by the
# driver that owns the device, never by this file.

use strict;
use warnings;

use JawnOS::Stage::Facts ();
use JawnOS::Stage::Mode ();
use JawnOS::Stage::Store ();
use Mojo::JSON qw(decode_json encode_json);

# Scene safety levels, lowest first: a guest scene may not cut power, black out
# the lights or lock a door; a home scene may cut power and black out; a trusted
# scene may also lock. The store validates the stored word; this map is the
# rank the runner compares, and an unknown value fails closed to guest.
my %SAFETY_RANK = ( guest => 0, home => 1, trusted => 2 );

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
	my $scene_safety = _scene_safety($scene_def->{'safety'});

	# The live facts the policy gate reads. Facts fails open (quiet defaults) and
	# marks a probe it could not read; a caller may pass `call_active`/`alarm_active`
	# because no safe in-request call probe exists.
	my $facts = eval { JawnOS::Stage::Facts::stage_facts($c, $opts) };
	$facts = {
		silence => 0, house_level => 'sound', padlock_locked => 0,
		call_active => undef, alarm_active => undef, probes => [], unknown => [],
	} unless ref $facts eq 'HASH';
	my $house_level = _text($facts->{'house_level'}) || 'sound';

	# The stored mode catalogue, so a saved mode overrides its compiled names. The
	# resolver validates each entry and reports the ones it ignored.
	my $definitions = _mode_definitions();

	my $resolution = JawnOS::Stage::Mode::stage_mode_resolve({
		scene_mode  => $mode,
		requested   => $requested,
		house_level => $house_level,
		definitions => $definitions,
		context     => {
			late_night     => $late_night,
			silence        => $facts->{'silence'},
			call_active    => $facts->{'call_active'},
			alarm_active   => $facts->{'alarm_active'},
			padlock_locked => $facts->{'padlock_locked'},
		},
	});

	# The values a `{param}` placeholder may draw on: every scalar runtime opt,
	# an explicit `params` hash, and the resolved volume/mode.
	my %params;
	for my $key ( keys %{ $opts } ) {
		next if ref $opts->{$key};
		$params{$key} = $opts->{$key} if defined $opts->{$key};
	}
	if (ref $opts->{'params'} eq 'HASH') {
		for my $key ( keys %{ $opts->{'params'} } ) {
			next if ref $opts->{'params'}{$key};
			$params{$key} = $opts->{'params'}{$key} if defined $opts->{'params'}{$key};
		}
	}
	$params{'volume'} = $resolution->{'volume'} if defined $resolution->{'volume'};
	$params{'mode'} = $resolution->{'mode'} if defined $resolution->{'mode'};

	my (@steps, $music);
	my $ok = $resolution->{'ok'} ? 1 : 0;
	my $policy_stop = $resolution->{'blocked'} || $resolution->{'deferred'};

	# An unresolvable mode is a refused run, not a list of steps that might still
	# act. The record still says what was asked for.
	if ($resolution->{'ok'}) {
		my $scene_steps = ref $scene_def->{'steps'} eq 'ARRAY' ? $scene_def->{'steps'} : [];
		foreach my $step ( @{ $scene_steps } ) {
			my $result = _run_step($c, $step, $opts, $resolution, $policy_stop, \%params, $scene_safety);
			push @steps, $result;
			$ok = 0 unless $result->{'ok'};
			$music = $result if ($result->{'type'} // '') eq 'music';
		}
	}

	# The resolved view of the run: the effective values, the reasons and the
	# substituted steps that were handed to the executor.
	my $resolved = {
		mode    => $resolution->{'mode'},
		safety  => $scene_safety,
		volume  => $resolution->{'volume'},
		values  => ref $resolution->{'values'} eq 'HASH' ? { %{ $resolution->{'values'} } } : {},
		reasons => ref $resolution->{'reasons'} eq 'ARRAY' ? [ @{ $resolution->{'reasons'} } ] : [],
		trace   => ref $resolution->{'trace'} eq 'ARRAY' ? [ @{ $resolution->{'trace'} } ] : [],
		steps   => [ map { $_->{'resolved'} } grep { ref $_->{'resolved'} eq 'HASH' } @steps ],
	};
	$resolved->{'definition_errors'} = [ @{ $resolution->{'definition_errors'} } ]
		if ref $resolution->{'definition_errors'} eq 'ARRAY' && @{ $resolution->{'definition_errors'} };

	my $result = {
		ok       => $ok ? 1 : 0,
		scene    => $name,
		room     => $room,
		safety   => $scene_safety,
		mode     => $resolution,
		steps    => \@steps,
		resolved => $resolved,
		facts    => $facts,
	};
	$result->{'music'} = $music if $music;
	my $force = _text($opts->{'force'});
	$result->{'force'} = $force if length $force;
	$result->{'error'} = $resolution->{'error'}
		if !$resolution->{'ok'} && length _text($resolution->{'error'});
	$result->{'definition_errors'} = $resolution->{'definition_errors'}
		if ref $resolution->{'definition_errors'} eq 'ARRAY' && @{ $resolution->{'definition_errors'} };

	my $run = {
		scene    => $name,
		room     => $room,
		safety   => $scene_safety,
		mode     => $resolution,
		steps    => \@steps,
		resolved => $resolved,
		facts    => $facts,
		started  => $started,
		finished => _now(),
		ok       => $result->{'ok'},
	};
	$run->{'music'} = $music if $music;
	$run->{'requested'} = $requested if defined $requested;
	$run->{'force'} = $force if length $force;
	$run->{'definition_errors'} = $resolution->{'definition_errors'}
		if ref $resolution->{'definition_errors'} eq 'ARRAY' && @{ $resolution->{'definition_errors'} };

	my $saved = eval { JawnOS::Stage::Store::stage_run_save($run) };
	$result->{'run'} = $run;
	$result->{'run_saved'} = (ref $saved eq 'HASH' && $saved->{'ok'}) ? 1 : 0;

	return $result;
}

sub _run_step {
	my ($c, $step, $opts, $resolution, $policy_stop, $params, $safety) = @_;
	$safety = _scene_safety($safety);
	$step = {} unless ref $step eq 'HASH';
	$params = {} unless ref $params eq 'HASH';
	my $type = lc _text($step->{'type'} // $step->{'do'} // '');
	$type = 'unknown' unless length $type;

	# Fill the placeholders once, so the executor and the run record see the same
	# step. `{volume}` and `{mode}` come from the resolution; the rest from opts.
	my $resolved_step = _resolve_step($step, $params);

	my $result;
	if ($type eq 'music') {
		$result = _music_step($c, $resolved_step, $opts, $resolution, $policy_stop);
	}
	elsif ($type eq 'mode' || $type eq 'volume') {
		$result = _mode_step($type, $resolution);
	}
	elsif ($type eq 'mixer' && $policy_stop) {
		$result = _policy_skip_step($type, $resolution);
	}
	elsif ($type eq 'mixer') {
		$result = _mixer_step($c, $resolved_step);
	}
	elsif ($type eq 'delay') {
		$result = _delay_step($resolved_step);
	}
	elsif ($type eq 'noop') {
		$result = { type => 'noop', ok => 1, applied => 1, skipped => 0 };
	}
	elsif ($type eq 'device' || $type eq 'ir' || $type eq 'pin' || $type eq 'light') {
		my $required = _required_safety($type, $resolved_step);
		if ($required && _safety_rank($safety) < _safety_rank($required->{'level'})) {
			$result = _safety_blocked_step($type, $resolved_step, $safety, $required);
		}
		elsif ($policy_stop) {
			$result = _policy_skip_step($type, $resolution);
		}
		else {
			$result = _driver_step($c, $type, $resolved_step, $opts, $resolution);
		}
	}
	else {
		$result = {
			type        => $type,
			ok          => 0,
			applied     => 0,
			skipped     => 0,
			unsupported => 1,
			error       => "unsupported step type '$type'",
		};
	}

	$result->{'resolved'} = _step_resolved($type, $resolved_step, $resolution, $result)
		unless ref $result->{'resolved'} eq 'HASH';
	return $result;
}

# A mode/volume step records the effective values; no receiver or engine driver
# applies them yet, so it says so instead of claiming a change.
sub _mode_step {
	my ($type, $resolution) = @_;
	return {
		type     => $type,
		ok       => $resolution->{'ok'} ? 1 : 0,
		applied  => 0,
		skipped  => 1,
		mode     => $resolution->{'mode'},
		volume   => $resolution->{'volume'},
		values   => _values_copy($resolution),
		reasons  => _list_copy($resolution, 'reasons'),
		trace    => _list_copy($resolution, 'trace'),
		blocked  => $resolution->{'blocked'} ? 1 : 0,
		deferred => $resolution->{'deferred'} ? 1 : 0,
		speech   => 'the resolved mode is recorded; no device driver has applied it yet',
	};
}

# A blocked or deferred scene must not reach the device driver. The step is
# understood and recorded (with its resolved values), but nothing is applied.
sub _policy_skip_step {
	my ($type, $resolution) = @_;
	my $noun = ($type // '') eq 'mixer' ? 'mixer' : 'device';
	my $speech = $resolution->{'blocked'}
		? "the house is blocking sound, so the $noun step did not run"
		: "a call is holding the sound, so the $noun step did not run";
	return {
		type     => $type,
		ok       => 1,
		applied  => 0,
		skipped  => 1,
		blocked  => $resolution->{'blocked'} ? 1 : 0,
		deferred => $resolution->{'deferred'} ? 1 : 0,
		speech   => $speech,
	};
}

# The safety level a scene declares, in one spelling. An absent level is home; a
# word this map does not know fails closed to guest rather than being trusted.
sub _scene_safety {
	my ($value) = @_;
	my $level = defined $value && !ref $value ? lc _text($value) : '';
	return 'home' unless length $level;
	return $level if $SAFETY_RANK{$level};
	return 'guest';
}

sub _safety_rank {
	my ($level) = @_;
	return $SAFETY_RANK{ _scene_safety($level) } // 0;
}

sub _safe_key {
	my ($value) = @_;
	my $key = lc _text($value);
	$key =~ s/[^a-z0-9]+/_/g;
	$key =~ s/^_+|_+$//g;
	return $key;
}

# A step that cuts power, blacks out the lights or works a lock needs a higher
# scene safety level. Returns { level, reason } or undef. The capability is the
# closed vocabulary in a device step's `set` hash.
sub _required_safety {
	my ($type, $step) = @_;
	return undef unless ($type // '') eq 'device' || $type eq 'ir' || $type eq 'pin' || $type eq 'light';
	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	for my $raw ( sort keys %{ $set } ) {
		next if ref $raw;
		my $capability = _safe_key($raw);
		my $value = $set->{$raw};
		next if ref $value;
		my $text = lc _text($value);
		if ($capability eq 'power' || $capability eq 'state' || $capability eq 'output') {
			return { level => 'home', reason => 'turn off a device' }
				if $text =~ /^(?:off|standby|stand-by|false|no|0)$/;
		}
		if ($capability eq 'look' || $capability eq 'light') {
			return { level => 'home', reason => 'black out the lights' }
				if $text =~ /^(?:blackout|off)$/;
		}
		if ($capability eq 'pwm' || $capability eq 'level' || $capability eq 'brightness') {
			my $pct = $text;
			$pct =~ s/\s+//g;
			$pct =~ s/%$//;
			return { level => 'home', reason => 'black out the lights' }
				if $pct =~ /^(?:0+(?:\.0+)?|blackout|off)$/;
		}
		if ($capability eq 'lock' || $capability eq 'unlock' || $capability eq 'padlock' || $capability eq 'door') {
			return { level => 'trusted', reason => 'work a lock' };
		}
	}
	return undef;
}

sub _safety_blocked_step {
	my ($type, $step, $safety, $required) = @_;
	my $level = $required->{'level'};
	my $speech = "the scene is marked $safety, below the $level level needed to $required->{'reason'}; the step did not run";
	my %result = (
		type             => $type,
		ok               => 0,
		applied          => 0,
		skipped          => 0,
		blocked          => 1,
		safety_blocked   => 1,
		safety           => $safety,
		required_safety  => $level,
		error            => $speech,
		speech           => $speech,
	);
	my $device = _text($step->{'device'});
	$result{'device'} = $device if length $device;
	return \%result;
}

# One fader of the house mix, in the Sound app's own spelling. A step is
# { type => 'mixer', target => ..., param => ..., value => ... } plus `index`
# for a patch source/route or `name` for a channel/app:
#
#   patch_source   name/gain/mute/<insert>.<control> through the engine
#   patch_route    gain/pan through the engine (target `route` is accepted)
#   channel        volume/mute of a house channel through sound_apps_set
#   app            level/volume of one app through sound_apps_set
#
# The engine is the authority on the patch: a refusal (no engine running, a
# muted route, an insert the source did not arm) is a named skip with ok => 1,
# exactly the DSP driver's contract, so a scene recorded for a house whose
# engine is off reports what did not happen instead of failing every later
# step. A step that names no such target, channel or app fails: that is the
# scene's own mistake, and the run must say so.
sub _mixer_step {
	my ($c, $step) = @_;
	$step = {} unless ref $step eq 'HASH';
	my $target = lc _text($step->{'target'});
	$target = 'patch_route' if $target eq 'route';
	my $param = _text($step->{'param'});
	# A patch source may spell its fader `name` (the route's spelling); a
	# channel or app step's `name` is the channel or app itself, never a fader.
	$param = _text($step->{'name'})
		if !length $param && $target eq 'patch_source';
	$param = lc $param;
	my $value = $step->{'value'};
	my $value_text = _text($value);

	my $fail = sub {
		my ($error) = @_;
		return {
			type    => 'mixer',
			ok      => 0,
			applied => 0,
			skipped => 0,
			target  => $target,
			param   => $param,
			error   => $error,
			speech  => $error,
		};
	};
	my $skip = sub {
		my ($error) = @_;
		return {
			type    => 'mixer',
			ok      => 1,
			applied => 0,
			skipped => 1,
			target  => $target,
			param   => $param,
			error   => $error,
			speech  => "$error, so the mixer change was not applied",
		};
	};

	if ($target eq 'patch_source' || $target eq 'patch_route') {
		my $index = _text($step->{'index'} // $step->{'source'} // $step->{'route'});
		return $fail->('a mixer step for a patch source or route needs its number')
			unless $index =~ /\A\d+\z/;
		my $param_ok = $target eq 'patch_source'
			? ($param eq 'gain' || $param eq 'mute'
				|| $param =~ /\A[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*\z/)
			: ($param eq 'gain' || $param eq 'pan');
		return $fail->($target eq 'patch_source'
			? 'a patch source fader is named gain, mute or <insert>.<control>'
			: 'a patch route fader is named gain or pan')
			unless $param_ok;
		return $fail->('a mixer value is a finite number')
			unless _mixer_finite($value_text);

		my $ready = eval { require JawnOS::Audio::Engine; 1 };
		my $available = $ready
			&& eval { JawnOS::Audio::Engine::audio_engine_available() ? 1 : 0 };
		return $skip->('the audio engine is not running on this machine')
			unless $available;

		my $reply = eval {
			$target eq 'patch_source'
				? JawnOS::Audio::Engine::audio_engine_patch_source_param(
					$index + 0, $param, $value_text + 0)
				: JawnOS::Audio::Engine::audio_engine_patch_param(
					$index + 0, $param, $value_text + 0);
		};
		if (ref $reply eq 'HASH' && $reply->{'ok'}) {
			my $what = $target eq 'patch_source'
				? "patch source $index" : "patch route $index";
			return {
				type    => 'mixer',
				ok      => 1,
				applied => 1,
				skipped => 0,
				target  => $target,
				index   => $index + 0,
				param   => $param,
				value   => $value_text + 0,
				speech  => "set $what $param to $value_text through the audio engine",
			};
		}
		my $error = (ref $reply eq 'HASH' && length _text($reply->{'error'}))
			? _text($reply->{'error'})
			: 'the audio engine refused the fader';
		return $skip->($error);
	}

	if ($target eq 'channel' || $target eq 'app') {
		my $name = _text($step->{'name'} // ($target eq 'channel'
			? $step->{'channel'} : $step->{'app'}));
		return $fail->("a mixer step for a $target names no $target")
			unless length $name;
		my ($volume, $muted, $level);
		if ($target eq 'channel') {
			return $fail->('a house channel fader is named volume or mute')
				unless $param eq 'volume' || $param eq 'mute';
			if ($param eq 'volume') {
				return $fail->('a channel volume is a number from 0 to 100')
					unless _mixer_finite($value_text)
						&& $value_text + 0 >= 0 && $value_text + 0 <= 100;
				$volume = $value_text + 0;
			}
			else {
				$muted = _mixer_onoff($value_text);
				return $fail->('a channel mute is on or off')
					unless defined $muted;
			}
		}
		else {
			return $fail->('an app fader is named level or volume')
				unless $param eq 'level' || $param eq 'volume';
			if ($param eq 'level') {
				return $fail->('an app level needs a value such as quiet')
					unless length $value_text;
				$level = lc $value_text;
			}
			else {
				return $fail->('an app volume is a number from 0 to 100')
					unless _mixer_finite($value_text)
						&& $value_text + 0 >= 0 && $value_text + 0 <= 100;
				$volume = $value_text + 0;
			}
		}

		my $reply = eval {
			&subs::sound_apps_set($target, $name, undef, $volume, $muted, $level)
		};
		if (ref $reply eq 'HASH' && $reply->{'ok'}) {
			return {
				type    => 'mixer',
				ok      => 1,
				applied => 1,
				skipped => 0,
				target  => $target,
				name    => $name,
				param   => $param,
				value   => $value_text,
				speech  => $target eq 'channel'
					? "set the $name channel $param to $value_text through Sound"
					: "set the $name app $param to $value_text through Sound",
			};
		}
		my $error = (ref $reply eq 'HASH' && length _text($reply->{'error'}))
			? _text($reply->{'error'})
			: 'the Sound app did not answer';
		return $fail->($error);
	}

	return $fail->("unknown mixer target '$target'"
		. ' (patch_source, patch_route, channel or app)');
}

# A finite decimal as the sound routes spell one. The text is already the
# placeholder-resolved value, so `{volume}` arrives here as its number.
sub _mixer_finite {
	my ($value) = @_;
	return 0 unless defined $value && !ref $value;
	return "$value" =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/ ? 1 : 0;
}

# A mute as the routes spell one: 1/0, yes/no, on/off, true/false.
sub _mixer_onoff {
	my ($value) = @_;
	$value = lc _text($value);
	return 1 if $value =~ /\A(?:1|yes|on|true)\z/;
	return 0 if $value =~ /\A(?:0|no|off|false)\z/;
	return undef;
}

sub _delay_step {
	my ($step) = @_;
	my $ms = _number($step->{'ms'} // $step->{'delay_ms'} // $step->{'delay'} // 0);
	$ms = 0 if $ms < 0;
	# A request must not wait on a scene. The first cut records the wanted delay
	# and waits no more than 50 ms of it.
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

# The cross-agent seam: a device/IR/pin step belongs to the driver. When the
# driver module is not in the tree the step is unsupported, exactly as before;
# when it is present but fails, the step fails with the driver's reason. This
# file never looks up a device or speaks a protocol itself.
#
# The driver also receives the resolved `values` and the effective `mode` in
# its `$opts`, so a sound device with `dsp => 'engine'` can map the mode's tone
# and dynamics (including a night overlay's `drc`) to the engine's master rack.
sub _skip_current_step {
	my ($c, $type, $step, $opts) = @_;
	return undef unless ($type // '') eq 'device';
	$step = {} unless ref $step eq 'HASH';
	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = grep { !ref $set->{$_} } keys %{ $set };
	return undef unless @keys;
	my $ready = eval {
		require JawnOS::Stage::Devices;
		require JawnOS::Stage::Driver;
		JawnOS::Stage::Driver->can('stage_device_state')
			&& JawnOS::Stage::Driver->can('stage_state_matches') ? 1 : 0;
	};
	return undef unless $ready;
	my $name = _text($step->{'device'});
	return undef unless length $name;
	my $room = _text($step->{'room'});
	$room = _text($opts->{'room'}) unless length $room;
	my $device = eval { JawnOS::Stage::Devices::stage_device_get($name, $room) };
	return undef unless ref $device eq 'HASH';
	my $current = eval { JawnOS::Stage::Driver::stage_device_state($device) };
	return undef unless ref $current eq 'HASH' && $current->{'ok'};
	my %requested = map { $_ => $set->{$_} } @keys;
	my $matches = eval { JawnOS::Stage::Driver::stage_state_matches($current->{'state'}, \%requested) };
	return undef unless $matches;
	my @parts = map { $_ . ' ' . _text($set->{$_}) } sort @keys;
	my $stored = _text($device->{'name'}) || $name;
	my $first = (sort @keys)[0];
	return {
		type       => 'device',
		step_type  => $type,
		ok         => 1,
		applied    => 0,
		assumed    => 0,
		skipped    => 1,
		device     => $stored,
		capability => $first,
		value      => _text($set->{$first}),
		state      => $current->{'state'},
		reason     => 'already at ' . join(', ', @parts),
		speech     => "'$stored' is already at " . join(', ', @parts) . '; skipped',
	};
}

sub _driver_step {
	my ($c, $type, $step, $opts, $resolution) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	if (my $skip = _skip_current_step($c, $type, $step, $opts)) {
		return $skip;
	}
	my $ready = eval {
		require JawnOS::Stage::Driver;
		JawnOS::Stage::Driver->can('stage_apply_step') ? 1 : 0;
	};
	unless ($ready) {
		return {
			type        => $type,
			ok          => 0,
			applied     => 0,
			skipped     => 0,
			unsupported => 1,
			error       => "unsupported step type '$type'",
		};
	}

	my %driver_opts = %{ $opts };
	if (ref $resolution eq 'HASH') {
		$driver_opts{'values'} = _values_copy($resolution);
		$driver_opts{'resolved_mode'} = $resolution->{'mode'};
	}

	my $applied = eval { JawnOS::Stage::Driver::stage_apply_step($c, $step, \%driver_opts) };
	if (my $error = $@) {
		$error =~ s/\s+\z//;
		return {
			type    => $type,
			ok      => 0,
			applied => 0,
			skipped => 0,
			error   => "stage driver failed: $error",
		};
	}
	unless (ref $applied eq 'HASH') {
		return {
			type    => $type,
			ok      => 0,
			applied => 0,
			skipped => 0,
			error   => 'stage driver returned no step result',
		};
	}

	my %result = %{ $applied };
	$result{'type'} = $type unless defined $result{'type'} && length $result{'type'};
	$result{'ok'} = $result{'ok'} ? 1 : 0;
	return \%result;
}

# The substituted form of a step, recorded on the step and in the run.
sub _resolve_step {
	my ($step, $params) = @_;
	my %copy = %{ $step };
	for my $key ( keys %copy ) {
		next if $key eq 'type' || $key eq 'do';
		$copy{$key} = _resolve_value($copy{$key}, $params);
	}
	return \%copy;
}

sub _resolve_value {
	my ($value, $params) = @_;
	if (ref $value eq 'HASH') {
		return { map { $_ => _resolve_value($value->{$_}, $params) } keys %{ $value } };
	}
	if (ref $value eq 'ARRAY') {
		return [ map { _resolve_value($_, $params) } @{ $value } ];
	}
	return $value if !defined $value || ref $value;
	return $value unless "$value" =~ /\{/;
	my $text = "$value";
	$text =~ s/\{([A-Za-z0-9_]+)\}/exists $params->{$1} ? $params->{$1} : "{$1}"/ge;
	return $text;
}

# The per-step resolved record: the substituted step, plus the effective values
# and the reasons/trace for a step that carries a resolution.
sub _step_resolved {
	my ($type, $step, $resolution, $result) = @_;
	my %resolved = %{ $step };
	$resolved{'type'} = $type;
	if ($type eq 'mode' || $type eq 'volume') {
		$resolved{'mode'} = $resolution->{'mode'};
		$resolved{'volume'} = $resolution->{'volume'};
		$resolved{'values'} = _values_copy($resolution);
	}
	if ($type eq 'mode' || $type eq 'volume'
		|| $type eq 'device' || $type eq 'ir' || $type eq 'pin' || $type eq 'light') {
		$resolved{'reasons'} = _list_copy($resolution, 'reasons');
		$resolved{'trace'} = _list_copy($resolution, 'trace');
	}
	if ($type eq 'music') {
		$resolved{'query'} = $result->{'query'} if defined $result->{'query'};
		$resolved{'machine'} = $result->{'machine'} if defined $result->{'machine'};
	}
	if ($type eq 'delay' && defined $result->{'ms'}) {
		$resolved{'ms'} = $result->{'ms'};
	}
	return \%resolved;
}

sub _values_copy {
	my ($resolution) = @_;
	return ref $resolution->{'values'} eq 'HASH' ? { %{ $resolution->{'values'} } } : {};
}

sub _list_copy {
	my ($resolution, $key) = @_;
	return ref $resolution->{$key} eq 'ARRAY' ? [ @{ $resolution->{$key} } ] : [];
}

# The stored mode catalogue, keyed by name. The resolver validates it; this only
# turns the store's list into the hash the resolver accepts.
sub _mode_definitions {
	my $list = eval { JawnOS::Stage::Store::stage_mode_list() };
	return {} unless ref $list eq 'ARRAY';
	my %definitions;
	for my $row ( @{ $list } ) {
		next unless ref $row eq 'HASH';
		my $name = _text($row->{'name'});
		next unless length $name;
		$definitions{$name} = $row;
	}
	return \%definitions;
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
		# A local play/resume answers with a speech string, not the named path's
		# result hash. Classify the known local failure speeches (a library miss,
		# a resume the player would not start, an empty player) as a failed step;
		# the success answers ("now playing", "Resumed", "Already playing") match none.
		my $local_failed = $speech =~ /found nothing to play|still paused|nothing loaded to resume|nothing to resume|could not (?:resume|play|start)|unable to (?:resume|play|start)|failed to (?:resume|play|start)/i;
		$ok = (length $speech && !$local_failed) ? 1 : 0;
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

# --------------------------------------------------------- scheduled scenes
#
# Clock (perl/Alarm.pl) asks the runner each pass whether a scheduled scene is
# due. The schedule list lives in one house-wide setting as JSON; a due entry is
# removed and its scene runs through stage_run_scene, so the stage_run row
# carries the effective values and reasons like any other recall (job 00000205).
my $SCHEDULE_APP = 'stage';
my $SCHEDULE_SETTING = 'scene_schedule';

sub _schedule_list {
	my $raw = eval { &subs::setting_grabber({ app => $SCHEDULE_APP, setting => $SCHEDULE_SETTING }) };
	return [] unless defined $raw && !ref $raw && length $raw;
	my $list = eval { decode_json($raw) };
	return ref $list eq 'ARRAY' ? [ grep { ref $_ eq 'HASH' } @{ $list } ] : [];
}

sub _schedule_write {
	my ($list) = @_;
	my $ok = eval {
		&subs::setting_setter({
			app     => $SCHEDULE_APP,
			setting => $SCHEDULE_SETTING,
			value   => encode_json($list),
		});
		1;
	};
	return $ok ? 1 : 0;
}

sub stage_scene_schedule {
	my ($spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	my $scene_name = _text($spec->{'scene'});
	my $room = _text($spec->{'room'});
	return { 'ok' => 0, 'error' => 'a scheduled scene needs a scene' }
		unless length $scene_name;
	my $scene = JawnOS::Stage::Store::stage_scene_get($scene_name, $room);
	return { 'ok' => 0, 'error' => "no scene named '$scene_name'" }
		unless ref $scene eq 'HASH';
	my $at = $spec->{'at'};
	return { 'ok' => 0, 'error' => 'a scheduled scene needs an at time (epoch ms)' }
		unless defined $at && !ref $at && $at =~ /^\d+$/;
	my $id = _text($spec->{'id'});
	$id = 'sched_' . _now() . '_' . int(rand(1e9)) unless length $id;
	my $entry = {
		id        => $id,
		scene     => _text($scene->{'name'}),
		room      => length $room ? $room : _text($scene->{'room'}),
		mode      => _text($spec->{'mode'}),
		requested => _text($spec->{'requested'}),
		at        => 0 + $at,
		created   => _now(),
	};
	my $list = _schedule_list();
	@{$list} = grep { _text($_->{'id'}) ne $id } @{$list};
	push @{$list}, $entry;
	_schedule_write($list);
	return { 'ok' => 1, 'schedule' => $entry };
}

sub stage_scene_schedules {
	return _schedule_list();
}

sub stage_schedule_next_time {
	my @times = sort { $a <=> $b }
		map { 0 + ($_->{'at'} // 0) }
		grep { ref $_ eq 'HASH' && defined $_->{'at'} }
		@{ _schedule_list() };
	return @times ? $times[0] : undef;
}

sub stage_schedule_tick {
	my ($now) = @_;
	$now = _now() unless defined $now && !ref $now && $now =~ /^\d+$/;
	$now = 0 + $now;
	my $list = _schedule_list();
	my (@due, @keep);
	for my $entry ( @{ $list } ) {
		if ((0 + ($entry->{'at'} // 0)) <= $now) { push @due, $entry; }
		else { push @keep, $entry; }
	}
	return [] unless @due;
	_schedule_write(\@keep);
	my @ran;
	for my $entry ( @due ) {
		my $opts = { room => _text($entry->{'room'}) };
		$opts->{'mode'} = _text($entry->{'mode'}) if length _text($entry->{'mode'});
		$opts->{'requested'} = _text($entry->{'requested'}) if length _text($entry->{'requested'});
		my $result = eval { stage_run_scene(undef, _text($entry->{'scene'}), $opts) };
		$result = { 'ok' => 0, 'error' => "$@" } unless ref $result eq 'HASH';
		$result->{'scheduled'} = 1;
		push @ran, { 'schedule' => $entry, 'result' => $result };
	}
	return \@ran;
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
