package JawnOS::Stage::Mode;

# Stage's compiled mode/level decision table.
#
# This is the settled rule set from docs/stage-roadmap.md §3.6, compiled into a
# small pure Perl resolver. The Prolog sketch in §10.7 is the specification and
# the proof-tree tool; it is deliberately *not* a runtime dependency here. The
# runner names a scene and a mode, this module expands the mode and the policy
# into device values, and the driver applies them. Nothing here reads a table,
# a setting, the network or an engine.
#
# A mode is a named overlay, not a second scene. Its `layer` says where it sits
# in the precedence chain, highest first:
#
#     safety/policy > context > content > room > base
#
# Silence, the house level and a call are checked first and can veto or defer
# the whole resolution. `night` is context, so it caps whatever content (`action`,
# `dialogue`) asked for. `movie`, `music` and `party` are room modes and supply
# the base level. Only `volume_offset` is additive; the other keys a mode names
# (bass, center, drc, ...) are tone/dynamics values that a later, higher layer may
# override. The result carries both the effective `values` and a `reasons`/`trace`
# chain, so "why is it 25?" has an answer.
#
# The vocabulary is closed: a name not in this table is an error, not a new mode.

use strict;
use warnings;
use Scalar::Util qw(looks_like_number);

# Mode definitions are house data in the roadmap; this table is the compiled
# first set. Keep one definition per line so a review can read the layers.
my %MODE_DEFINITIONS = (
	movie    => { layer => 'room',    volume        => 30 },
	music    => { layer => 'room',    volume        => 35 },
	party    => { layer => 'room',    volume        => 40, bass => 3 },
	action   => { layer => 'content', volume_offset => 8,  bass => 2, drc => 'wide' },
	dialogue => { layer => 'content', volume_offset => 4,  center => 4, drc => 'compressed' },
	cinema   => { layer => 'picture', picture => 'cinema', motion => 'cinematic' },
	sports   => { layer => 'picture', picture => 'sports', motion => 'smooth' },
	game     => { layer => 'picture', picture => 'game',   motion => 'immediate' },
	night    => { layer => 'context', max_volume    => 25, drc => 'compressed' },
);

# `passive` is the Silence app's fourth level even though the resolver docs name
# the four audible house levels; it means "inherit the house base", so it is an
# allowed, non-blocking level.
my %HOUSE_LEVELS = map { $_ => 1 } qw(passive sound quiet mute silence);

# The single source of truth for a mode-definition key and the role it plays.
# The resolver validates stored rows against this map, _tone_values copies only
# `tone` keys into `values`, and the Datalog spec in scripts/stage_logic.pl
# builds its facts from this map. A new tone key is one edit here: it validates,
# passes through to `values`, and reaches the spec automatically. A new role the
# resolver and spec do not model fails closed instead of being guessed at.
#
#   layer  - where the mode sits in the precedence chain (required)
#   volume - the room/base level a mode supplies
#   offset - an additive content offset (the only addition)
#   cap    - a context ceiling, never a floor
#   tone   - a device tone/dynamics value copied through to `values`
#
# The map is package data so a test can localize one key to prove the single-edit
# property; production callers use stage_mode_key_role()/stage_mode_key_roles().
our %MODE_KEY_ROLES = (
	layer         => 'layer',
	volume        => 'volume',
	volume_offset => 'offset',
	max_volume    => 'cap',
	bass          => 'tone',
	center        => 'tone',
	drc           => 'tone',
	picture       => 'tone',
	motion        => 'tone',
);

# A stored mode row is house data, so the resolver validates it against a closed
# vocabulary before it can change a result. `room`, `content`, `context` and
# `picture` are the layers the roadmap names; the definition keys are the ones
# the compiled table already uses. `name`, `version` and `updated` are store
# metadata, not definition keys. An entry the resolver cannot read is ignored
# (and listed in `definition_errors`) rather than allowed to crash a request.
my %MODE_LAYERS = map { $_ => 1 } qw(room content context picture);
my %MODE_META = map { $_ => 1 } qw(name version updated);

# The declared keys and their roles. A caller (the Datalog spec, a test) asks
# these instead of restating the vocabulary, so the list lives in one place.
sub stage_mode_key_role {
	my ($key) = @_;
	return undef unless defined $key && !ref $key;
	return $MODE_KEY_ROLES{$key};
}

sub stage_mode_keys {
	return sort keys %MODE_KEY_ROLES;
}

sub stage_mode_key_roles {
	return { %MODE_KEY_ROLES };
}

# Return a fresh copy so a caller cannot edit the compiled table in place.
# Called in list context this is the definition hash itself; in scalar context
# it is the usual hashref.
sub stage_mode_definitions {
	my %copy = map { $_ => { %{ $MODE_DEFINITIONS{$_} } } } keys %MODE_DEFINITIONS;
	return wantarray ? %copy : \%copy;
}

sub _tone_values {
	my ($definition, $into) = @_;
	return unless ref $definition eq 'HASH';
	for my $key (keys %{ $definition }) {
		next unless ($MODE_KEY_ROLES{$key} // '') eq 'tone';
		$into->{$key} = $definition->{$key};
	}
	return;
}

# Validate one stored definition. Returns (cleaned hashref, undef) or
# (undef, error sentence). The cleaned copy never carries store metadata.
sub _clean_definition {
	my ($entry) = @_;
	return (undef, 'definition must be an object') unless ref $entry eq 'HASH';
	my %clean;
	for my $key (sort keys %{ $entry }) {
		next if $MODE_META{$key};
		my $role = $MODE_KEY_ROLES{$key};
		return (undef, "unknown definition key '$key'") unless defined $role;
		my $value = $entry->{$key};
		if ($role eq 'layer') {
			return (undef, 'layer must be a name')
				unless defined $value && !ref $value && length $value;
			return (undef, "unknown layer '$value'") unless $MODE_LAYERS{$value};
			$clean{'layer'} = "$value";
		}
		elsif ($role eq 'tone') {
			# A tone value is either a number (bass, center) or a name (drc).
			return (undef, "$key must be a value")
				unless defined $value && !ref $value && length $value;
			$clean{$key} = looks_like_number($value) ? 0 + $value : "$value";
		}
		else {
			return (undef, "$key must be a number")
				unless defined $value && !ref $value && looks_like_number($value);
			$clean{$key} = 0 + $value;
		}
	}
	return (undef, 'layer is required') unless defined $clean{'layer'} && length $clean{'layer'};
	return (\%clean, undef);
}

# The compiled table plus the valid stored definitions. The runner passes the
# store's catalogue here; a stored entry overrides its compiled name, and a bad
# entry is skipped with a reason. The compiled table fills every name the store
# does not name.
sub _mode_map {
	my ($definitions) = @_;
	my %modes = %MODE_DEFINITIONS;
	my @errors;
	return (\%modes, \@errors) unless ref $definitions eq 'HASH';
	for my $name (sort keys %{ $definitions }) {
		next if !defined $name || ref $name || !length $name;
		my ($clean, $error) = _clean_definition($definitions->{$name});
		if ($error) {
			push @errors, { name => "$name", error => $error };
			next;
		}
		$modes{$name} = $clean;
	}
	return (\%modes, \@errors);
}

# Public form of the catalogue: the compiled table plus every valid stored
# definition. The resolver and the dev-only Datalog specification both read
# this, so the spec cannot drift from the resolver's own validation.
sub stage_mode_catalogue {
	my ($definitions) = @_;
	return _mode_map($definitions);
}

sub _failure {
	my ($mode, $error) = @_;
	return {
		ok       => 0,
		mode     => $mode,
		volume   => undef,
		blocked  => 0,
		deferred => 0,
		values   => { volume => undef },
		reasons  => [ { layer => 'mode', source => $mode, value => undef, result => $error } ],
		trace    => [ $error ],
		error    => $error,
	};
}

# A policy stop is not an error: the request was understood, it just may not be
# heard now. `mode` still names what was asked for, and the reason is the answer.
sub _stop {
	my ($mode, $layer, $source, $blocked, $deferred, $result) = @_;
	return {
		ok       => 1,
		mode     => $mode,
		volume   => undef,
		blocked  => $blocked  ? 1 : 0,
		deferred => $deferred ? 1 : 0,
		values   => { volume => undef },
		reasons  => [ { layer => $layer, source => $source, value => undef, result => $result } ],
		trace    => [ $result ],
	};
}

sub stage_mode_resolve {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';

	my $scene_mode = defined $opts->{'scene_mode'} && length $opts->{'scene_mode'}
		? "$opts->{'scene_mode'}"
		: 'movie';
	my $requested = defined $opts->{'requested'} && length $opts->{'requested'}
		? "$opts->{'requested'}"
		: undef;
	my $context = ref $opts->{'context'} eq 'HASH' ? $opts->{'context'} : {};
	my $house_level = defined $opts->{'house_level'} && length $opts->{'house_level'}
		? "$opts->{'house_level'}"
		: 'sound';

	# The compiled table plus the stored catalogue the runner passes in. A stored
	# entry that fails validation is ignored; the errors travel with every answer.
	my ($modes, $definition_errors) = _mode_map($opts->{'definitions'});

	# `mode` is the overlay the person asked for. With no content mode the room
	# mode is the whole answer.
	my $mode = defined $requested ? $requested : $scene_mode;

	# The live facts the gate saw, carried on every result. `silence` and
	# `padlock_locked` are explicit flags; the rest name the level or action.
	my %policy = (
		silence        => $context->{'silence'}        ? 1 : 0,
		house_level    => $house_level,
		call_active    => $context->{'call_active'}    ? 1 : 0,
		alarm_active   => $context->{'alarm_active'}   ? 1 : 0,
		padlock_locked => $context->{'padlock_locked'} ? 1 : 0,
	);
	my $finish = sub {
		my ($answer) = @_;
		$answer->{'definition_errors'} = [ @{ $definition_errors } ] if @{ $definition_errors };
		$answer->{'facts'} = { %policy };
		return $answer;
	};

	# ---- the closed vocabulary ----------------------------------------------
	# Validate before the policy gate so an unknown name is always an error, even
	# when the house happens to be silent.
	my $scene_definition = $modes->{$scene_mode};
	return $finish->( _failure($mode, "unknown mode '$scene_mode'") ) unless $scene_definition;
	return $finish->( _failure($mode, "mode '$scene_mode' is not a room mode") )
		unless ($scene_definition->{'layer'} // '') eq 'room';

	my $request_definition;
	if (defined $requested) {
		$request_definition = $modes->{$requested};
		return $finish->( _failure($mode, "unknown mode '$requested'") ) unless $request_definition;
		return $finish->( _failure($mode, "mode '$requested' is not a content or picture mode") )
			unless ($request_definition->{'layer'} // '') =~ /^(?:content|picture)$/;
	}

	return $finish->( _failure($mode, "unknown house level '$house_level'") )
		unless $HOUSE_LEVELS{$house_level};

	# ---- safety and policy: the highest layer -------------------------------
	# Silence is absolute. A muted house blocks media. A ringing alarm blocks it
	# too; a call defers it. These are checked before any volume arithmetic, so a
	# blocked request never has a number to write. The padlock is carried below as
	# a fact and a reason, but it does not stop a play or a level by itself - it
	# vetoes door/lock steps in the driver.
	if ($context->{'silence'} || $house_level eq 'silence') {
		my $source = $context->{'silence'} ? 'silence' : 'house_level';
		my $result = $source eq 'silence'
			? 'house silenced; blocked'
			: 'house level silence; blocked';
		return $finish->( _stop($mode, 'safety', $source, 1, 0, $result) );
	}
	if ($house_level eq 'mute') {
		return $finish->( _stop($mode, 'safety', 'house_level', 1, 0, 'house level mute; media blocked') );
	}
	if ($context->{'alarm_active'}) {
		return $finish->( _stop($mode, 'safety', 'alarm_active', 1, 0, 'alarm active; media blocked') );
	}
	if ($context->{'call_active'}) {
		return $finish->( _stop($mode, 'policy', 'call_active', 0, 1, 'call active; deferred') );
	}

	# ---- room/base: the floor -----------------------------------------------
	my $has_base_override = defined $opts->{'base_volume'};
	my $base = $has_base_override ? $opts->{'base_volume'} : $scene_definition->{'volume'};
	if (!defined $base || !looks_like_number($base)) {
		return $finish->( _failure($mode, $has_base_override
			? 'base_volume must be a number'
			: "mode '$scene_mode' has no base volume") );
	}

	my $volume = $base + 0;
	my %values;
	_tone_values($scene_definition, \%values);

	my @reasons;
	my @trace;
	# The padlock reason is a safety-layer fact without a veto. It is recorded
	# before the base so a reader sees why a lock-specific step will later be
	# refused even though the media resolved.
	if ($context->{'padlock_locked'}) {
		push @reasons, {
			layer  => 'safety',
			source => 'padlock_locked',
			value  => 1,
			result => 'padlock locked; door/lock steps vetoed, media unaffected',
		};
		push @trace, 'padlock locked; media unaffected';
	}
	push @reasons, {
		layer  => $has_base_override ? 'base' : ($scene_definition->{'layer'} // 'room'),
		source => $has_base_override ? 'base_volume' : $scene_mode,
		value  => $volume,
		result => "base $volume",
	};

	# ---- content: the requested overlay --------------------------------------
	# A content mode asks for an offset (and its tone values). It builds on the
	# room base and is added before any context cap, which is why `action` can
	# ask for 38 and still resolve to 25 at night.
	if (defined $requested) {
		my $offset = $request_definition->{'volume_offset'} // 0;
		$volume += $offset;
		my $result = "base $base + $requested $offset = $volume";
		push @reasons, {
			layer  => ($request_definition->{'layer'} // 'content'),
			source => $requested,
			value  => $offset,
			result => $result,
		};
		push @trace, $result;
		_tone_values($request_definition, \%values);
	}
	else {
		push @trace, "base $volume";
	}

	# ---- context: caps and overrides ----------------------------------------
	# `late_night` is the `night` mode on the context layer. Its values win over
	# the content mode's, and its max_volume is a cap, never a floor: a quiet
	# room stays where it is.
	if ($context->{'late_night'}) {
		my $night = $modes->{'night'};
		my $cap = $night->{'max_volume'};
		_tone_values($night, \%values);

		my $result;
		if (defined $cap && $volume > $cap) {
			$volume = $cap;
			$result = "night cap $cap => $volume";
		}
		elsif (defined $cap) {
			$result = "night cap $cap (no change) => $volume";
		}
		else {
			$result = "night context => $volume";
		}
		push @reasons, {
			layer  => 'context',
			source => 'night',
			value  => $cap,
			result => $result,
		};
		push @trace, $result;
	}

	# ---- the device's own ceiling -------------------------------------------
	my $device_max = defined $opts->{'device_max'} ? $opts->{'device_max'} : 100;
	return $finish->( _failure($mode, 'device_max must be a number') )
		unless looks_like_number($device_max);
	if ($volume > $device_max) {
		$volume = $device_max + 0;
		my $result = "device cap $device_max => $volume";
		push @reasons, {
			layer  => 'device',
			source => 'device_max',
			value  => $device_max,
			result => $result,
		};
		push @trace, $result;
	}

	$values{'volume'} = $volume;
	return $finish->({
		ok       => 1,
		mode     => $mode,
		volume   => $volume,
		blocked  => 0,
		deferred => 0,
		values   => \%values,
		reasons  => \@reasons,
		trace    => \@trace,
	});
}

1;
