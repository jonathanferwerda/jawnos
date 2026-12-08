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
use Scalar::Util qw(looks_like_number);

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

# Build the engine plan for one resolved mode. `$opts` carries `mode` and the
# resolver's `values` hash. A neutral mode, or a plan with nothing to change,
# returns ok => 1 and an empty control list.
sub stage_mode_dsp {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';

	my $mode = lc _text($opts->{'mode'});
	my $values = ref $opts->{'values'} eq 'HASH' ? $opts->{'values'} : {};

	my @controls;
	my @reasons;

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
		push @reasons, $db == $wanted
			? "$tone $wanted dB on " . join('/', @{ $EQ_BANDS{$tone} })
			: "$tone $wanted dB clamped to $db dB on " . join('/', @{ $EQ_BANDS{$tone} });
	}

	# ---- dynamics: compressor, limiter and maximizer ------------------------
	my $drc = lc _text($values->{'drc'});
	$drc = $MODE_DRC{$mode} // '' unless length $drc;
	# `night` is the context overlay and always takes the night profile, even
	# when the content mode asked for `wide`.
	$drc = 'night' if $mode eq 'night';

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
		push @reasons, "drc $drc on the master rack";
	}

	return {
		ok       => 1,
		mode     => length $mode ? $mode : undef,
		controls => \@controls,
		reasons  => \@reasons,
	};
}

1;
