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
	night    => { layer => 'context', max_volume    => 25, drc => 'compressed' },
);

# `passive` is the Silence app's fourth level even though the resolver docs name
# the four audible house levels; it means "inherit the house base", so it is an
# allowed, non-blocking level.
my %HOUSE_LEVELS = map { $_ => 1 } qw(passive sound quiet mute silence);

# Keys a mode uses to describe its layer/level, not a device tone value. They
# are handled by the resolver and never copied straight into `values`.
my %NOT_TONE = map { $_ => 1 } qw(layer volume volume_offset max_volume);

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
		next if $NOT_TONE{$key};
		$into->{$key} = $definition->{$key};
	}
	return;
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

	# `mode` is the overlay the person asked for. With no content mode the room
	# mode is the whole answer.
	my $mode = defined $requested ? $requested : $scene_mode;

	# ---- the closed vocabulary ----------------------------------------------
	# Validate before the policy gate so an unknown name is always an error, even
	# when the house happens to be silent.
	my $scene_definition = $MODE_DEFINITIONS{$scene_mode};
	return _failure($mode, "unknown mode '$scene_mode'") unless $scene_definition;
	return _failure($mode, "mode '$scene_mode' is not a room mode")
		unless ($scene_definition->{'layer'} // '') eq 'room';

	my $request_definition;
	if (defined $requested) {
		$request_definition = $MODE_DEFINITIONS{$requested};
		return _failure($mode, "unknown mode '$requested'") unless $request_definition;
		return _failure($mode, "mode '$requested' is not a content mode")
			unless ($request_definition->{'layer'} // '') eq 'content';
	}

	return _failure($mode, "unknown house level '$house_level'")
		unless $HOUSE_LEVELS{$house_level};

	# ---- safety and policy: the highest layer -------------------------------
	# Silence is absolute. A muted house blocks media. A call defers it. These
	# are checked before any volume arithmetic, so a blocked request never has a
	# number to write.
	if ($context->{'silence'} || $house_level eq 'silence') {
		my $source = $context->{'silence'} ? 'silence' : 'house_level';
		my $result = $source eq 'silence'
			? 'house silenced; blocked'
			: 'house level silence; blocked';
		return _stop($mode, 'safety', $source, 1, 0, $result);
	}
	if ($house_level eq 'mute') {
		return _stop($mode, 'safety', 'house_level', 1, 0, 'house level mute; media blocked');
	}
	if ($context->{'call_active'}) {
		return _stop($mode, 'policy', 'call_active', 0, 1, 'call active; deferred');
	}

	# ---- room/base: the floor -----------------------------------------------
	my $has_base_override = defined $opts->{'base_volume'};
	my $base = $has_base_override ? $opts->{'base_volume'} : $scene_definition->{'volume'};
	if (!defined $base || !looks_like_number($base)) {
		return _failure($mode, $has_base_override
			? 'base_volume must be a number'
			: "mode '$scene_mode' has no base volume");
	}

	my $volume = $base + 0;
	my %values;
	_tone_values($scene_definition, \%values);

	my @reasons;
	my @trace;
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
			layer  => 'content',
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
		my $night = $MODE_DEFINITIONS{'night'};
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
	return _failure($mode, 'device_max must be a number') unless looks_like_number($device_max);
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
	return {
		ok       => 1,
		mode     => $mode,
		volume   => $volume,
		blocked  => 0,
		deferred => 0,
		values   => \%values,
		reasons  => \@reasons,
		trace    => \@trace,
	};
}

1;
