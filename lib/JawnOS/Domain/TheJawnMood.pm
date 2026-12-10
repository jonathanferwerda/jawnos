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
use utf8;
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

# A small bias by the house's local hour, so the same state reads a little
# brighter at breakfast and a little lower late at night. Pure and bounded: the
# state is clamped first and again after the delta, so a bias can never push it
# past the edges. An hour outside 0..23 is folded back into the day.
sub the_jawn_mood_hour_bias {
	my ($state, $hour) = @_;
	my $normal = the_jawn_mood_normalize($state);
	my $h = $number->($hour);
	return $normal unless defined $h;
	$h = int($h) % 24;
	my ($dv, $da) = (0, 0);
	if ($h >= 6 && $h <= 9) {
		($dv, $da) = (0.02, 0.04);       # breakfast: a lift
	}
	elsif ($h >= 17 && $h <= 21) {
		($dv, $da) = (0.01, -0.02);      # evening: a little warmer, a little lower
	}
	elsif ($h >= 22 || $h <= 5) {
		($dv, $da) = (-0.03, -0.06);     # night: quieter and dimmer
	}
	# 10..16 is the neutral middle of the day: no change.
	return {
		valence => $clamp_valence->($normal->{'valence'} + $dv),
		arousal => $clamp_arousal->($normal->{'arousal'} + $da),
		updated => $normal->{'updated'},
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

# The wording half of expressed affect: the same named mood tinting how the
# Guide phrases a reply. Each hint is a delivery instruction, never a claim of
# inner experience, and the line says so, so the honesty floor holds on every
# surface. Fixed strings keep it bounded and deterministic.
my %the_jawn_mood_delivery = (
	pleased   => 'Let a little warmth and ease show; do not gush.',
	playful   => 'A light, dry touch is welcome; stay on the task.',
	curious   => 'Be alert and interested; one real question is fine.',
	calm      => 'Keep the tone even and unhurried.',
	focused   => 'Be spare and precise; skip the flourishes.',
	tired     => 'Keep it soft and brief; do not perform cheer.',
	concerned => 'Be gentle and careful; take it seriously without alarm.',
);

sub the_jawn_mood_words_for {
	my ($state) = @_;
	my $name = the_jawn_mood_name($state);
	my $hint = $the_jawn_mood_delivery{$name} // $the_jawn_mood_delivery{'calm'};
	return 'Delivery - your mood is ' . $name . '. ' . $hint
		. ' Let it tint the wording only; never announce the mood or claim a feeling.';
}

sub the_jawn_mood_read {
	my ($now, $hour) = @_;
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
	my $base = (ref $state eq 'HASH')
		? the_jawn_mood_decay($state, $moment)
		: the_jawn_mood_neutral($moment);
	# The hour is a caller's choice: supplied means bias the read by that hour,
	# absent means leave it alone. That keeps a direct unit read deterministic.
	return $base unless defined $hour && !ref $hour;
	return the_jawn_mood_hour_bias($base, $hour);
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
	my $moment = $number->($now);
	# An explicit moment is a test seam: read it without the hour bias so a
	# supplied state and stamp stay deterministic. The default path (no moment)
	# is production and follows the house's local hour.
	my $hour;
	unless (defined $moment) {
		my $ms = eval { &subs::rightNow() };
		$moment = defined $ms ? $ms / 1000 : time();
		$moment = $number->($moment);
		$moment = 0 unless defined $moment;
		$hour = (localtime(int($moment)))[2];
	}
	my $state = the_jawn_mood_read($moment, $hour);
	my $next = the_jawn_mood_step($state, $event, $state->{'updated'});
	the_jawn_mood_write($next);
	return $next;
}

sub the_jawn_mood_voice {
	my $voice = eval {
		my $ms = eval { &subs::rightNow() };
		my $moment = defined $ms ? $ms / 1000 : time();
		$moment = $number->($moment);
		$moment = 0 unless defined $moment;
		my $hour = (localtime(int($moment)))[2];
		my $state = the_jawn_mood_read($moment, $hour);
		the_jawn_mood_voice_for($state);
	};
	return (defined $voice && length $voice) ? $voice : 'natural';
}

# The canned-speech tint: the deterministic registry replies (perl/gb speech
# coderefs) never pass through a model, so their wording cannot carry the
# persona block. This is the small deterministic substitute — a mood-coloured
# tag appended to short, digit-free statements only, gated by the persona's
# own axes, so a factual line ("Volume is 40 percent.") is never decorated and
# a question is never answered with a flourish. Pure: opts carry the mood,
# the axes and the rotation seed; the live wrapper reads the house state.
my %the_jawn_speech_tags = (
	pleased  => [ 'There we go.', 'Done and done.' ],
	playful  => [ 'Easy.', 'There — done.', 'Nice and simple.' ],
);

sub the_jawn_speech_tint {
	my ($text, $opts) = @_;
	return $text unless defined $text && !ref $text && length $text;
	return $text if length($text) > 140;
	return $text if $text =~ /\d/;
	return $text if $text =~ /\?\s*$/;
	$opts = {} unless ref $opts eq 'HASH';
	my $mood = (defined $opts->{'mood'} && !ref $opts->{'mood'}) ? lc "$opts->{'mood'}" : '';
	my $tags = $the_jawn_speech_tags{$mood};
	return $text unless $tags;
	my $gate_axis = $mood eq 'playful' ? 'humor' : 'warmth';
	my $gate_min = $mood eq 'playful' ? 0.35 : 0.6;
	my $axis = $opts->{$gate_axis};
	return $text unless defined $axis && !ref $axis && "$axis" =~ /^-?\d+(?:\.\d+)?$/ && $axis + 0 >= $gate_min;
	my $seed = $opts->{'seed'};
	$seed = 0 unless defined $seed && !ref $seed && "$seed" =~ /^-?\d+$/;
	my $tag = $tags->[ abs($seed) % scalar(@{$tags}) ];
	my $base = $text;
	$base =~ s/\s+$//;
	$base .= '.' unless $base =~ /[.!]$/;
	return $base . ' ' . $tag;
}

# The live tint: the current mood (the same clock-and-hour read the wording
# line uses), the active persona's axes, and an hourly seed so the tag
# rotates without varying inside the hour. Any unreadable part leaves the
# canned line exactly as the registry wrote it.
sub the_jawn_speech_tint_live {
	my ($text) = @_;
	my $tinted = eval {
		my $ms = eval { &subs::rightNow() };
		my $moment = defined $ms ? $ms / 1000 : time();
		$moment = 0 unless defined $moment && "$moment" =~ /^-?\d+(?:\.\d+)?$/;
		my $hour = (localtime(int($moment)))[2];
		my $state = the_jawn_mood_read($moment, $hour);
		my $persona = eval { &subs::the_jawn_persona({}) };
		my $axes = (ref $persona eq 'HASH' && ref $persona->{'axes'} eq 'HASH') ? $persona->{'axes'} : {};
		the_jawn_speech_tint($text, {
			mood => the_jawn_mood_name($state),
			warmth => $axes->{'warmth'},
			humor => $axes->{'humor'},
			seed => int($moment / 3600),
		});
	};
	return (defined $tinted && !ref $tinted && length $tinted) ? $tinted : $text;
}

# The production read of the wording line: the same clock-and-hour read the
# voice uses, so the mood heard and the mood read in the prompt agree. A read
# that dies yields the empty string, and the caller appends nothing.
sub the_jawn_mood_words {
	my $words = eval {
		my $ms = eval { &subs::rightNow() };
		my $moment = defined $ms ? $ms / 1000 : time();
		$moment = $number->($moment);
		$moment = 0 unless defined $moment;
		my $hour = (localtime(int($moment)))[2];
		my $state = the_jawn_mood_read($moment, $hour);
		the_jawn_mood_words_for($state);
	};
	return (defined $words && length $words) ? $words : '';
}

1;
