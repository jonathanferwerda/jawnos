package subs;

# The persona's bounded mood: a tiny valence/arousal state with a 45-minute
# half-life. It is a designed affect, not a claim of feeling: a handful of
# scalars, a decay curve and two deterministic maps onto the face presets and
# the existing speech profiles. The pure functions never touch the database; the
# wrappers read and write one settings row and swallow every failure so a bad
# row or a missing database can never break a turn. See
# docs/personality-roadmap.md (slice 4, "Affect and initiative").
use strict;
use warnings;
use JSON::PP ();

my $THE_JAWN_MOOD_NEUTRAL_AROUSAL = 0.30;
my $THE_JAWN_MOOD_HALF_LIFE = 2700;   # seconds

# Event deltas (valence, arousal). An unknown event decays and changes nothing.
my %the_jawn_mood_event_delta = (
	praise   => [ 0.18,  0.04 ],
	success  => [ 0.10,  0.03 ],
	greeting => [ 0.07,  0.03 ],
	dislike  => [ -0.20, 0.05 ],
	failure  => [ -0.14, 0.08 ],
	refusal  => [ -0.12, 0.06 ],
	rest     => [ 0.02, -0.12 ],
);

# A finite number, or undef. Refuses refs and anything that is not a plain
# decimal so a malformed settings row falls back to neutral instead of dying.
my $number = sub {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	return undef unless "$value" =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/;
	return $value + 0;
};

my $clamp_valence = sub {
	my ($value) = @_;
	return -1 if $value < -1;
	return 1 if $value > 1;
	return $value;
};

my $clamp_arousal = sub {
	my ($value) = @_;
	return 0 if $value < 0;
	return 1 if $value > 1;
	return $value;
};

sub the_jawn_mood_neutral {
	my ($now) = @_;
	my $updated = $number->($now);
	$updated = 0 unless defined $updated;
	return {
		valence => 0,
		arousal => $THE_JAWN_MOOD_NEUTRAL_AROUSAL,
		updated => $updated,
	};
}

sub the_jawn_mood_normalize {
	my ($state, $now) = @_;
	my $moment = $number->($now);
	my $hash = ref $state eq 'HASH' ? $state : {};
	my $valence = $number->($hash->{'valence'});
	my $arousal = $number->($hash->{'arousal'});
	my $updated = $number->($hash->{'updated'});
	$valence = 0 unless defined $valence;
	$arousal = $THE_JAWN_MOOD_NEUTRAL_AROUSAL unless defined $arousal;
	# A state with no usable stamp is fresh: stamp it now, so it does not decay.
	$updated = defined $moment ? $moment : 0 unless defined $updated;
	return {
		valence => $clamp_valence->($valence),
		arousal => $clamp_arousal->($arousal),
		updated => $updated,
	};
}

sub the_jawn_mood_decay {
	my ($state, $now) = @_;
	my $moment = $number->($now);
	my $normal = the_jawn_mood_normalize($state, $moment);
	$moment = $normal->{'updated'} unless defined $moment;
	my $dt = $moment - $normal->{'updated'};
	my ($valence, $arousal) = ($normal->{'valence'}, $normal->{'arousal'});
	if ($dt > 0) {
		my $factor = 0.5 ** ($dt / $THE_JAWN_MOOD_HALF_LIFE);
		$valence = $valence * $factor;
		$arousal = $THE_JAWN_MOOD_NEUTRAL_AROUSAL
			+ ($arousal - $THE_JAWN_MOOD_NEUTRAL_AROUSAL) * $factor;
	}
	return {
		valence => $clamp_valence->($valence),
		arousal => $clamp_arousal->($arousal),
		updated => $moment,
	};
}

sub the_jawn_mood_step {
	my ($state, $event, $now) = @_;
	my $decayed = the_jawn_mood_decay($state, $now);
	my $delta;
	if (defined $event && !ref $event) {
		$delta = $the_jawn_mood_event_delta{ lc $event };
	}
	my $valence = $decayed->{'valence'};
	my $arousal = $decayed->{'arousal'};
	if ($delta) {
		$valence += $delta->[0];
		$arousal += $delta->[1];
	}
	return {
		valence => $clamp_valence->($valence),
		arousal => $clamp_arousal->($arousal),
		updated => $decayed->{'updated'},
	};
}

sub the_jawn_mood_name {
	my ($state) = @_;
	my $normal = the_jawn_mood_normalize($state);
	my ($valence, $arousal) = ($normal->{'valence'}, $normal->{'arousal'});
	return 'concerned' if $valence <= -0.30 && $arousal >= 0.55;
	return 'tired'     if $valence <= -0.30;
	return 'playful'   if $valence >= 0.35 && $arousal >= 0.60;
	return 'pleased'   if $valence >= 0.35;
	return 'curious'   if $arousal >= 0.65;
	return 'focused'   if $arousal <= 0.18;
	return 'calm';
}

sub the_jawn_mood_voice_for {
	my ($state) = @_;
	my $normal = the_jawn_mood_normalize($state);
	my ($valence, $arousal) = ($normal->{'valence'}, $normal->{'arousal'});
	return 'excited' if $valence >= 0.45 && $arousal >= 0.60;
	return 'warm'    if $valence >= 0.18;
	return 'sad'     if $valence <= -0.30;
	return 'calm'    if $arousal <= 0.22;
	return 'natural';
}

sub the_jawn_mood_read {
	my ($now) = @_;
	my $moment = $number->($now);
	unless (defined $moment) {
		# rightNow() is epoch milliseconds; the half-life is in seconds.
		my $ms = eval { &subs::rightNow() };
		$moment = defined $ms ? $ms / 1000 : time();
		$moment = $number->($moment);
		$moment = 0 unless defined $moment;
	}
	my $raw = eval {
		&subs::setting_grabber({
			app => '__president',
			setting => 'the_jawn_mood',
			device => 'all',
		});
	};
	my $state = (defined $raw && !ref $raw && length $raw)
		? eval { JSON::PP::decode_json($raw) }
		: undef;
	return the_jawn_mood_neutral($moment)
		unless ref $state eq 'HASH';
	return the_jawn_mood_decay($state, $moment);
}

sub the_jawn_mood_write {
	my ($state) = @_;
	my $normal = the_jawn_mood_normalize($state);
	my $json = eval { JSON::PP::encode_json($normal) };
	return 0 unless defined $json;
	my $written = eval {
		&subs::setting_setter({
			app => '__president',
			setting => 'the_jawn_mood',
			device => 'all',
			value => $json,
		});
	};
	return $written ? 1 : 0;
}

sub the_jawn_mood_event {
	my ($event, $now) = @_;
	my $state = the_jawn_mood_read($now);
	my $next = the_jawn_mood_step($state, $event, $state->{'updated'});
	the_jawn_mood_write($next);
	return $next;
}

sub the_jawn_mood_voice {
	my $voice = eval {
		my $state = the_jawn_mood_read();
		the_jawn_mood_voice_for($state);
	};
	return (defined $voice && length $voice) ? $voice : 'natural';
}

1;
