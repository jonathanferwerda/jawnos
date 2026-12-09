package JawnOS::Stage::Dsp;

# Stage's compiled mode -> DSP plan.
#
# A resolved mode carries tone/dynamics values (`bass`, `center`, `drc`) in
# `values`; this module turns those values into concrete controls on the JawnOS
# audio engine's master rack. It is a pure, deterministic table: no table read,
# no setting, no network and no Datalog/Prolog. The driver owns *whether* the
# engine may be addressed (a sound device with `dsp => 'engine'`); this module
# only says what to set.
#
# The contract is the engine's real master rack (docs/studio-effects.md):
#
#   master_eq.b32 .. master_eq.b16k   one fader per octave, -12 .. +12 dB
#   master_comp.thresh/attack/ratio/release/mix
#   master_limiter.ceiling/release
#   master_maximizer.ceiling/loudness
#
# `bass` moves the 125 Hz and 250 Hz faders; `center` moves the 1 kHz and 2 kHz
# faders. Both are clamped to the EQ's ±12 dB travel. A tone value the resolver
# did not carry is left alone; a mode with no tone and no dynamics change is a
# neutral, empty plan (`ok => 1, controls => []`).
#
# The mapping above stays pure. The pending plan below is the one piece of state
# this module keeps: when a Stage recall reaches a sound device that opted into
# `dsp => 'engine'`, the plan is written to a per-machine settings row
# (`stage_dsp_plan`) so the next Music/Studio transport can arm the master rack
# from cold. It is a setting, not a table, because it is one small per-machine
# value and the ordinary settings sync already carries it.
#
# The dynamics table is deliberately one small hash so a review can read the
# whole mapping. Values are inside the engine's wire ranges:
#
#   thresh -60..0 dB, attack 1..200 ms, ratio 1..20, release 50..1000 ms,
#   mix 0..1, ceiling -24..0 dB, limiter release 10..500 ms,
#   maximizer loudness 0..1.
#
# `wide` preserves transients; `compressed` narrows them for dialogue; `night`
# is the context overlay, with a tighter limiter ceiling and a lower maximizer
# loudness than `compressed`. Attack/release are milliseconds on the wire; the
# engine converts them to seconds (`InsertKind::native_value`).

use strict;
use warnings;
use Mojo::JSON qw(decode_json encode_json);
use Scalar::Util qw(looks_like_number);

# The per-machine settings row that holds the plan a transport should arm.
my $PLAN_SETTING = 'stage_dsp_plan';

# A tone key and the master-EQ bands it drives. The two bands are adjacent so a
# bass or centre lift reads as a shelf rather than a single spike.
my %EQ_BANDS = (
	bass   => [qw(b125 b250)],
	center => [qw(b1k b2k)],
);

# The EQ fader travel in dB (GraphicEq::MAX_DB).
my $EQ_MIN_DB = -12;
my $EQ_MAX_DB = 12;

# The dynamics profiles. Every number is inside the engine range named above.
my %DRC_PROFILE = (
	wide => {
		master_comp => {
			thresh  => -18,
			attack  => 30,
			ratio   => 2,
			release => 250,
			mix     => 0.25,
		},
		master_limiter => {
			ceiling => 0,
			release => 100,
		},
		master_maximizer => {
			ceiling  => 0,
			loudness => 0,
		},
	},
	compressed => {
		master_comp => {
			thresh  => -24,
			attack  => 10,
			ratio   => 4,
			release => 150,
			mix     => 0.5,
		},
		master_limiter => {
			ceiling => -3,
			release => 80,
		},
		master_maximizer => {
			ceiling  => -1,
			loudness => 0.35,
		},
	},
	night => {
		master_comp => {
			thresh  => -28,
			attack  => 8,
			ratio   => 5,
			release => 120,
			mix     => 0.6,
		},
		master_limiter => {
			ceiling => -9,
			release => 60,
		},
		master_maximizer => {
			ceiling  => -6,
			loudness => 0.2,
		},
	},
);

# The rack's neutral state: what a mode that changes nothing leaves behind, so
# a live patch does not keep the previous scene's dynamics. `mix => 0` is the
# compressor's dry path; an open ceiling and no loudness leave the programme
# alone. The EQ's Stage-owned bands are reset in `stage_mode_dsp`.
my %NEUTRAL_PROFILE = (
	master_comp => {
		thresh  => 0,
		attack  => 30,
		ratio   => 1,
		release => 250,
		mix     => 0,
	},
	master_limiter => {
		ceiling => 0,
		release => 100,
	},
	master_maximizer => {
		ceiling  => 0,
		loudness => 0,
	},
);

# The rack's control order, so a plan and its test are stable.
my %DRC_CONTROLS = (
	master_comp      => [qw(thresh attack ratio release mix)],
	master_limiter   => [qw(ceiling release)],
	master_maximizer => [qw(ceiling loudness)],
);

# A mode's default dynamics when `values` does not carry `drc`. The resolver
# already supplies these; the fallback keeps a direct caller honest.
my %MODE_DRC = (
	movie    => '',
	music    => '',
	party    => '',
	action   => 'wide',
	dialogue => 'compressed',
	night    => 'night',
);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _clamp_db {
	my ($value) = @_;
	$value = $EQ_MIN_DB if $value < $EQ_MIN_DB;
	$value = $EQ_MAX_DB if $value > $EQ_MAX_DB;
	return 0 + $value;
}

sub _now {
	my $now = eval { &subs::rightNow() };
	return defined $now && !ref $now ? $now : time() * 1000;
}

# The machine a plan belongs to: an explicit target when the recall names one,
# otherwise this machine's Stage identity. A plan never floats to the house.
sub _machine {
	my ($opts) = @_;
	my $machine = ref $opts eq 'HASH' ? _text($opts->{'machine'}) : '';
	return $machine if length $machine;
	my $ready = eval { require JawnOS::Stage::Store; 1 };
	return '' unless $ready;
	my $fallback = eval { JawnOS::Stage::Store::stage_store_machine() };
	return '' unless defined $fallback && !ref $fallback;
	$fallback =~ s/^\s+|\s+$//g;
	return $fallback;
}

# A control list as the JSON record keeps it: a name and a numeric value, in
# order. Anything else is dropped rather than written as a plan the engine
# could not read.
sub _clean_controls {
	my ($controls) = @_;
	my @clean;
	for my $control ( ref $controls eq 'ARRAY' ? @{ $controls } : () ) {
		next unless ref $control eq 'HASH';
		my $name = _text($control->{'name'});
		next unless length $name;
		my $value = $control->{'value'};
		next if !defined $value || ref $value || !looks_like_number($value);
		push @clean, { name => $name, value => 0 + $value };
	}
	return \@clean;
}

# Build the engine plan for one resolved mode. `$opts` carries `mode` and the
# resolver's `values` hash. A neutral mode, or a plan with nothing to change,
# returns ok => 1 and an empty control list. `neutral => 1` asks for a live
# rack reset instead: the Stage-owned EQ bands and the dynamics a mode does not
# name are returned to neutral, so the previous scene does not linger on a
# running patch. The pending plan is always built without it, so Music's own
# master settings are never overwritten by a transport arm.
sub stage_mode_dsp {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';

	my $mode = lc _text($opts->{'mode'});
	my $values = ref $opts->{'values'} eq 'HASH' ? $opts->{'values'} : {};
	my $neutral = $opts->{'neutral'} ? 1 : 0;

	my @controls;
	my @reasons;
	my %tone_set;

	# ---- tone: the master EQ ------------------------------------------------
	for my $tone (qw(bass center)) {
		next unless exists $values->{$tone};
		my $raw = $values->{$tone};
		next if ref $raw;
		unless (looks_like_number($raw)) {
			push @reasons, "ignored $tone: not a number";
			next;
		}
		my $wanted = 0 + $raw;
		my $db = _clamp_db($wanted);
		for my $band ( @{ $EQ_BANDS{$tone} } ) {
			push @controls, { name => "master_eq.$band", value => $db };
		}
		$tone_set{$tone} = 1;
		push @reasons, $db == $wanted
			? "$tone $wanted dB on " . join('/', @{ $EQ_BANDS{$tone} })
			: "$tone $wanted dB clamped to $db dB on " . join('/', @{ $EQ_BANDS{$tone} });
	}

	if ($neutral) {
		# Only the bands a resolved mode can move. The rest of the graphic EQ
		# belongs to the house and a neutral scene must not flatten it.
		for my $tone (qw(bass center)) {
			next if $tone_set{$tone};
			for my $band ( @{ $EQ_BANDS{$tone} } ) {
				push @controls, { name => "master_eq.$band", value => 0 };
			}
		}
	}

	# ---- dynamics: compressor, limiter and maximizer ------------------------
	my $drc = lc _text($values->{'drc'});
	$drc = $MODE_DRC{$mode} // '' unless length $drc;
	# `night` is the context overlay and always takes the night profile, even
	# when the content mode asked for `wide`.
	$drc = 'night' if $mode eq 'night';

	my $drc_set = 0;
	if (!length $drc) {
		push @reasons, 'no dynamics change';
	}
	elsif (!exists $DRC_PROFILE{$drc}) {
		push @reasons, "no dynamics change: unknown drc '$drc'";
	}
	else {
		my $profile = $DRC_PROFILE{$drc};
		for my $insert (qw(master_comp master_limiter master_maximizer)) {
			my $values_for = $profile->{$insert};
			next unless ref $values_for eq 'HASH';
			for my $control ( @{ $DRC_CONTROLS{$insert} } ) {
				next unless exists $values_for->{$control};
				push @controls, {
					name  => "$insert.$control",
					value => 0 + $values_for->{$control},
				};
			}
		}
		$drc_set = 1;
		push @reasons, "drc $drc on the master rack";
	}

	if ($neutral && !$drc_set) {
		for my $insert (qw(master_comp master_limiter master_maximizer)) {
			my $values_for = $NEUTRAL_PROFILE{$insert};
			for my $control ( @{ $DRC_CONTROLS{$insert} } ) {
				next unless exists $values_for->{$control};
				push @controls, {
					name  => "$insert.$control",
					value => 0 + $values_for->{$control},
				};
			}
		}
		push @reasons, 'neutral dynamics';
	}

	return {
		ok       => 1,
		mode     => length $mode ? $mode : undef,
		controls => \@controls,
		reasons  => \@reasons,
	};
}

# Remember a plan for the machine that should arm it on the next transport.
# `$opts->{'machine'}` is the recall's target; absent, it is this machine.
# Returns { ok, machine, mode, controls, updated } or { ok => 0, error }.
# A plan with no controls is still remembered: recalling a neutral mode clears
# a previous plan instead of leaving it armed.
sub stage_dsp_remember {
	my ($plan, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'no plan to remember' }
		unless ref $plan eq 'HASH' && $plan->{'ok'};

	my $machine = _machine($opts);
	return { ok => 0, error => 'no machine to remember the plan for' }
		unless length $machine;

	my $mode = $plan->{'mode'};
	$mode = undef if !defined $mode || ref $mode;
	$mode = "$mode" if defined $mode;
	my $controls = _clean_controls($plan->{'controls'});
	my $record = {
		mode     => $mode,
		controls => $controls,
		updated  => _now(),
	};

	my $written = eval {
		&subs::setting_setter({
			app     => 'stage',
			setting => $PLAN_SETTING,
			device  => $machine,
			value   => encode_json($record),
		});
		1;
	};
	return { ok => 0, error => 'could not write the pending plan', machine => $machine }
		unless $written;

	return {
		ok       => 1,
		machine  => $machine,
		mode     => $record->{'mode'},
		controls => $controls,
		updated  => $record->{'updated'},
	};
}

# Read the pending plan for a machine. A missing or malformed row is ignored,
# never a crash: the caller then behaves exactly as it did before arming.
sub stage_dsp_pending {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $machine = _machine($opts);
	return undef unless length $machine;

	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $PLAN_SETTING,
			device  => $machine,
		})
	};
	return undef unless defined $raw && !ref $raw && length $raw;

	my $record = eval { decode_json($raw) };
	return undef unless ref $record eq 'HASH';
	return undef unless ref $record->{'controls'} eq 'ARRAY';

	my $mode = $record->{'mode'};
	$mode = undef if !defined $mode || ref $mode;
	$mode = "$mode" if defined $mode;
	my $updated = _text($record->{'updated'});
	return {
		ok       => 1,
		mode     => $mode,
		controls => _clean_controls($record->{'controls'}),
		updated  => length $updated ? $updated : undef,
	};
}

# Merge a pending plan into Music's master rack. Pure: no setting, no engine.
#
# `$master` is the insert-name list the transport gets ("master_eq",
# "master_maximizer", ...), `$values` is its { name, value } list. Every insert
# the plan names joins `$master` when it is missing; a control whose name is
# already in `$values` takes the plan's value; a new control is appended. Music's
# own controls the plan does not name are left exactly as they were.
sub stage_dsp_merge_master {
	my ($master, $values, $plan) = @_;
	my @master = ref $master eq 'ARRAY' ? @{ $master } : ();
	my @values = map { ref $_ eq 'HASH' ? { %{ $_ } } : $_ }
		(ref $values eq 'ARRAY' ? @{ $values } : ());
	my $controls = (ref $plan eq 'HASH' && ref $plan->{'controls'} eq 'ARRAY')
		? $plan->{'controls'} : [];
	return { master => \@master, values => \@values } unless @{ $controls };

	my %insert = map { !ref $_ ? ($_ => 1) : () } @master;
	my %index;
	for my $i (0 .. $#values) {
		next unless ref $values[$i] eq 'HASH';
		my $name = _text($values[$i]{'name'});
		$index{$name} = $i if length $name;
	}

	for my $control ( @{ $controls } ) {
		next unless ref $control eq 'HASH';
		my $name = _text($control->{'name'});
		next unless length $name;
		my $value = $control->{'value'};
		next if !defined $value || ref $value || !looks_like_number($value);
		$value = 0 + $value;

		# The insert is the part before the first dot. A plan that names a
		# track-shaped control (no dot) is still an insert name of its own.
		my ($insert) = split /\./, $name, 2;
		if (defined $insert && length $insert && !$insert{$insert}) {
			push @master, $insert;
			$insert{$insert} = 1;
		}

		if (exists $index{$name}) {
			my %entry = %{ $values[ $index{$name} ] };
			$entry{'name'} = $name;
			$entry{'value'} = $value;
			$values[ $index{$name} ] = \%entry;
		}
		else {
			push @values, { name => $name, value => $value };
			$index{$name} = $#values;
		}
	}

	return { master => \@master, values => \@values };
}

1;
