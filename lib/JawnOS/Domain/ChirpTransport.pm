package subs;

# ChirpTransport: the frame bytes on the 48 kHz ultrasonic link. A frame rides
# as a short burst of four tones (two bits per symbol) after a fixed preamble
# and a one-byte length. The ultrasonic profile is 18.5-20 kHz at 48 kHz; the
# bench profile is 1-2.5 kHz at 8 kHz so the codec can be tested on an ordinary
# machine without a speaker and microphone. No audio device, socket or database
# is touched here; the caller hands in PCM and gets PCM or bytes back.
use strict;
use warnings;
use utf8;
use Math::Trig qw(pi);

# The ultrasonic profile is paced to fit one two-second slot. A presence frame
# is 19 bytes (13 header, 2 payload, 4 origin tag) and a full frame is 33; at a
# twenty millisecond stride that is 1.7 s and 2.8 s. Presence fits with room for
# the lead and tail the listener pads around it; a full sixteen-byte payload is
# one slot too long, so a message that large uses the fragment type across two
# slots. Twelve milliseconds is 576 samples at 48 kHz: the Goertzel bin is 83 Hz
# wide and the tones are 500 Hz apart, with a two millisecond fade at each end.
# The eight millisecond gap is the one the room needs: at these frequencies a
# speaker and microphone keep ringing into the next symbol if the gap is a few
# milliseconds, and the previous tone then beats the new one in the detector.
# The bench profile keeps its older twenty-five millisecond stride, which is what
# the fixtures pin.
our %CHIRP_TRANSPORT = (
	ultrasonic => {
		rate      => 48000,
		tones     => [ 18500, 19000, 19500, 20000 ],
		symbol_ms => 12,
		gap_ms    => 8,
		preamble  => [ 0, 3, 0, 1 ],
		amp       => 9000,
	},
	bench => {
		rate      => 8000,
		tones     => [ 1000, 1500, 2000, 2500 ],
		symbol_ms => 20,
		gap_ms    => 5,
		preamble  => [ 0, 3, 0, 1 ],
		amp       => 9000,
	},
);

sub chirp_transport_profile {
	my ($name) = @_;
	$name = 'ultrasonic' unless defined $name && length $name;
	my $profile = $CHIRP_TRANSPORT{lc $name};
	return undef unless ref $profile eq 'HASH';
	return {
		%{$profile},
		tones    => [ @{ $profile->{'tones'} } ],
		preamble => [ @{ $profile->{'preamble'} } ],
	};
}

sub chirp_transport_symbols {
	my ($bytes, $profile) = @_;
	$profile ||= &chirp_transport_profile('ultrasonic');
	return () unless ref $profile eq 'HASH' && defined $bytes;
	return () if length($bytes) > 255;
	my @symbols = @{ $profile->{'preamble'} || [] };
	my $body = pack('C', length($bytes)) . $bytes;
	for my $byte (unpack('C*', $body)) {
		push @symbols, (($byte >> 6) & 3, ($byte >> 4) & 3, ($byte >> 2) & 3, $byte & 3);
	}
	return @symbols;
}

sub chirp_transport_pcm {
	my ($bytes, $profile) = @_;
	$profile ||= &chirp_transport_profile('ultrasonic');
	return '' unless ref $profile eq 'HASH' && defined $bytes;
	my @symbols = &chirp_transport_symbols($bytes, $profile);
	my $rate = $profile->{'rate'} + 0;
	my $tone_n = int($rate * $profile->{'symbol_ms'} / 1000);
	my $gap_n = int($rate * $profile->{'gap_ms'} / 1000);
	my $edge = int($rate * 0.002);    # 2 ms fade at each end, so the burst does not click
	my $amp = $profile->{'amp'} + 0;
	my $tones = $profile->{'tones'};
	my $pcm = '';
	foreach my $symbol (@symbols) {
		my $freq = $tones->[$symbol] // 0;
		for my $i (0 .. $tone_n - 1) {
			my $env = 1.0;
			$env = $i / $edge if $edge > 0 && $i < $edge;
			$env = ($tone_n - 1 - $i) / $edge if $edge > 0 && $tone_n - 1 - $i < $edge;
			$pcm .= pack('s<', int($amp * $env * sin(2 * pi * $freq * $i / $rate)));
		}
		$pcm .= "\0\0" x $gap_n;
	}
	return $pcm;
}

# How long the burst for these bytes lasts, trailing gap included. A caller
# compares it with the slot to decide whether a frame must be split.
sub chirp_transport_burst_ms {
	my ($bytes, $profile) = @_;
	$profile ||= &chirp_transport_profile('ultrasonic');
	return 0 unless ref $profile eq 'HASH' && defined $bytes;
	my @symbols = &chirp_transport_symbols($bytes, $profile);
	return scalar(@symbols) * ($profile->{'symbol_ms'} + $profile->{'gap_ms'});
}

# The Hann window and the recurrence coefficient depend only on the window
# length and the tone, not on the samples. A full frame asks for thousands of
# windows over the same few tones, so caching them keeps a live scan inside the
# slot instead of spending seconds recomputing cosines.
our %CHIRP_HANN;
our %CHIRP_GOERTZEL_COS;

sub _chirp_transport_hann {
	my ($n) = @_;
	my $hann = $CHIRP_HANN{$n};
	unless ($hann) {
		$hann = [ map { 0.5 - 0.5 * cos(2 * pi * $_ / ($n - 1)) } 0 .. $n - 1 ];
		$CHIRP_HANN{$n} = $hann if keys(%CHIRP_HANN) < 16;
	}
	return $hann;
}

sub _chirp_transport_goertzel_cos {
	my ($n, $k) = @_;
	my $key = $n . ':' . $k;
	my $c = $CHIRP_GOERTZEL_COS{$key};
	unless (defined $c) {
		$c = 2 * cos(2 * pi * $k / $n);
		$CHIRP_GOERTZEL_COS{$key} = $c if keys(%CHIRP_GOERTZEL_COS) < 128;
	}
	return $c;
}

sub chirp_transport_tone_power {
	my ($samples, $rate, $freq) = @_;
	my $n = ref $samples eq 'ARRAY' ? scalar @{$samples} : 0;
	return 0 unless $n > 1 && $rate > 0;
	my $k = int(0.5 + $n * $freq / $rate);
	my $hann = &_chirp_transport_hann($n);
	my $c = &_chirp_transport_goertzel_cos($n, $k);
	my ($s1, $s2) = (0, 0);
	my $i = 0;
	foreach my $h (@{$hann}) {
		my $s0 = $samples->[$i++] * $h + $c * $s1 - $s2;
		$s2 = $s1;
		$s1 = $s0;
	}
	return $s1 * $s1 + $s2 * $s2 - $c * $s1 * $s2;
}

# The four tone powers of one window, or undef when the window runs past the
# buffer. Kept private: the symbol picker and the scanner both walk windows.
sub _chirp_symbol_powers {
	my ($pcm, $profile, $offset) = @_;
	my $rate = $profile->{'rate'} + 0;
	my $n = int($rate * $profile->{'symbol_ms'} / 1000);
	return undef if $offset < 0 || length($pcm) < ($offset + $n) * 2;
	my @samples = unpack('s<*', substr($pcm, $offset * 2, $n * 2));
	my $tones = $profile->{'tones'};
	my $nt = scalar @{$tones};
	my $hann = &_chirp_transport_hann($n);
	# All four tones share one pass over the samples: the window and the
	# sample indexing are paid once per symbol instead of once per tone.
	my @cos = map {
		my $freq = $tones->[$_];
		&_chirp_transport_goertzel_cos($n, int(0.5 + $n * $freq / $rate));
	} 0 .. $nt - 1;
	my @s1 = (0) x $nt;
	my @s2 = (0) x $nt;
	for my $i (0 .. $n - 1) {
		my $v = $samples[$i] * $hann->[$i];
		for my $t (0 .. $nt - 1) {
			my $s0 = $v + $cos[$t] * $s1[$t] - $s2[$t];
			$s2[$t] = $s1[$t];
			$s1[$t] = $s0;
		}
	}
	my @power;
	for my $t (0 .. $nt - 1) {
		$power[$t] = $s1[$t] * $s1[$t] + $s2[$t] * $s2[$t] - $cos[$t] * $s1[$t] * $s2[$t];
	}
	return \@power;
}

# One symbol from a window. With $ratio, the winning tone must also beat the
# runner-up by that factor, which is how the scanner tells a real preamble from a
# window straddling two tones: a burst read half a symbol early may still pick the
# right tone by a hair, and a byte decoded from there is the previous symbol.
#
# With $search_ms, the window is tried a millisecond either side of the predicted
# start and the best contrast wins. A speaker and a microphone are separate
# streams even on one card and drift apart by a few milliseconds across a
# second-long frame; re-centring every symbol absorbs that instead of letting it
# walk the window into the neighbouring tone by the end of the burst.
sub chirp_transport_symbol_at {
	my ($pcm, $profile, $offset, $ratio, $search_ms) = @_;
	return undef unless ref $profile eq 'HASH' && defined $pcm;
	my $rate = $profile->{'rate'} + 0;
	my $search = (defined $search_ms && $search_ms > 0) ? int($rate * $search_ms / 1000) : 0;
	my $step = $search ? int($rate / 1000) : 1;
	my ($pick, $pick_contrast) = (undef, -2);
	for (my $d = -$search; $d <= $search; $d += $step) {
		my $power = &_chirp_symbol_powers($pcm, $profile, $offset + $d);
		next unless $power;
		my ($best, $best_i, $second) = (-1, 0, 0);
		for my $i (0 .. $#{$power}) {
			if ($power->[$i] > $best) { $second = $best; $best = $power->[$i]; $best_i = $i }
			elsif ($power->[$i] > $second) { $second = $power->[$i] }
		}
		my $contrast = ($best - $second) / ($best + $second + 1);
		if ($contrast > $pick_contrast) {
			$pick_contrast = $contrast;
			$pick = [ $best_i, $best, $second ];
		}
	}
	return undef unless $pick;
	if (defined $ratio && $ratio > 1 && $pick->[1] < $pick->[2] * $ratio) {
		return undef;
	}
	return $pick->[0];
}

sub chirp_transport_decode {
	my ($pcm, $profile, $args) = @_;
	$profile ||= &chirp_transport_profile('ultrasonic');
	$args ||= {};
	return { ok => 0, error => 'profile' } unless ref $profile eq 'HASH';
	return { ok => 0, error => 'short' } unless defined $pcm && length($pcm) >= 2;
	my $rate = $profile->{'rate'} + 0;
	my $stride = int($rate * (($profile->{'symbol_ms'} + $profile->{'gap_ms'}) / 1000));
	return { ok => 0, error => 'stride' } unless $stride > 0;
	my $start = $args->{'start'} // 0;
	$start = 0 unless $start =~ /^\d+$/;
	my $search_ms = $args->{'search_ms'};
	$search_ms = int(($profile->{'gap_ms'} || 0) / 2)
		unless defined $search_ms && $search_ms =~ /^\d+$/;
	my $preamble = $profile->{'preamble'} || [];
	for my $i (0 .. $#{$preamble}) {
		my $symbol = &chirp_transport_symbol_at($pcm, $profile, $start + $i * $stride, undef, $search_ms);
		return { ok => 0, error => 'preamble' }
			unless defined $symbol && $symbol == $preamble->[$i];
	}
	my $pos = $start + scalar(@{$preamble}) * $stride;
	my $read_byte = sub {
		my ($at) = @_;
		my $value = 0;
		for my $i (0 .. 3) {
			my $symbol = &chirp_transport_symbol_at($pcm, $profile, $at + $i * $stride, undef, $search_ms);
			return undef unless defined $symbol;
			$value = ($value << 2) | $symbol;
		}
		return $value;
	};
	my $len = $read_byte->($pos);
	return { ok => 0, error => 'length' } unless defined $len && $len <= 64;
	my $bytes = '';
	$pos += 4 * $stride;
	for my $i (0 .. $len - 1) {
		my $byte = $read_byte->($pos + $i * 4 * $stride);
		return { ok => 0, error => 'short' } unless defined $byte;
		$bytes .= chr($byte);
	}
	return {
		ok      => 1,
		bytes   => $bytes,
		length  => $len,
		symbols => scalar(@{$preamble}) + 4 * (1 + $len),
	};
}

# Find a burst inside a capture. A recorder starts a few milliseconds either
# side of the slot it was asked for, so the listener cannot assume the preamble
# is at offset zero; it walks the first fraction of a second at a coarse step,
# matches a preamble whose four tones each dominate their neighbours, and then
# decodes a whole frame from there. The step is well inside one symbol, so a
# misalignment only trims the window, never skips a symbol. The dominance test is
# what rejects a window over the tail of the previous symbol, which would otherwise
# decode a plausible frame one symbol early.
#
# Several offsets can satisfy the preamble, and a window a few milliseconds early
# still decodes while keeping the previous symbol's ring in the runner-up. The
# scan therefore decodes every match and keeps the one whose weakest symbol has
# the cleanest winner, which is the window centred on the tones.
sub _chirp_transport_frame_quality {
	my ($pcm, $profile, $offset, $length) = @_;
	my $rate = $profile->{'rate'} + 0;
	my $stride = int($rate * (($profile->{'symbol_ms'} + $profile->{'gap_ms'}) / 1000));
	return 0 unless $length && $stride > 0;
	my $worst;
	for my $i (0 .. 4 * (1 + $length) - 1) {
		my $power = &_chirp_symbol_powers($pcm, $profile, $offset + $i * $stride);
		next unless $power;
		my ($best, $second) = (0, 0);
		for my $p (@{$power}) {
			if ($p > $best) { $second = $best; $best = $p }
			elsif ($p > $second) { $second = $p }
		}
		my $ratio = $best / ($second + 1);
		$worst = $ratio if !defined $worst || $ratio < $worst;
	}
	return defined $worst ? $worst : 0;
}

# Peak and RMS of the frame's own samples, used with the sender's advertised
# playback level to estimate how far the speaker is from this microphone.
sub _chirp_transport_level {
	my ($pcm, $profile, $offset, $symbols) = @_;
	return { peak => 0, rms => 0 } unless defined $pcm && ref $profile eq 'HASH' && $symbols;
	my $rate = $profile->{'rate'} + 0;
	my $stride = int($rate * (($profile->{'symbol_ms'} + $profile->{'gap_ms'}) / 1000));
	my $bytes = int($symbols) * $stride * 2;
	my $start = int($offset) * 2;
	return { peak => 0, rms => 0 } if $bytes <= 0 || $start < 0 || $start >= length($pcm);
	my @samples = unpack('s<*', substr($pcm, $start, $bytes));
	my ($peak, $sum) = (0, 0);
	foreach my $sample (@samples) {
		my $abs = $sample < 0 ? -$sample : $sample;
		$peak = $abs if $abs > $peak;
		$sum += $sample * $sample;
	}
	return {
		peak => $peak,
		rms  => scalar(@samples) ? int(sqrt($sum / scalar(@samples)) + 0.5) : 0,
	};
}

sub chirp_transport_scan {
	my ($pcm, $profile, $args) = @_;
	$profile ||= &chirp_transport_profile('ultrasonic');
	$args ||= {};
	return { ok => 0, error => 'profile' } unless ref $profile eq 'HASH';
	return { ok => 0, error => 'short' } unless defined $pcm && length($pcm) >= 2;
	my $rate = $profile->{'rate'} + 0;
	my $from_ms = $args->{'from_ms'} // 0;
	my $to_ms = $args->{'to_ms'} // 400;
	my $step_ms = $args->{'step_ms'} // 4;
	# Real room audio rarely gives a tone three times its runner-up; the
	# preamble pattern plus the frame HMAC are what reject a false match.
	my $ratio = $args->{'ratio'} // 1.2;
	# The coarse scan already walks offsets at `step_ms`, so a search around
	# every candidate repeats the same windows many times over. Match the
	# preamble at the step itself, rank the matches with the four preamble
	# symbols, then refine the winner to a millisecond and decode it once.
	my $search_ms = $args->{'search_ms'};
	$search_ms = 0 unless defined $search_ms && $search_ms =~ /^\d+$/;
	my $decode_search = $args->{'decode_search_ms'};
	$decode_search = 1 unless defined $decode_search && $decode_search =~ /^\d+$/;
	$from_ms = 0 unless $from_ms =~ /^\d+$/;
	$to_ms = $from_ms unless $to_ms =~ /^\d+$/ && $to_ms >= $from_ms;
	$step_ms = 1 unless $step_ms =~ /^\d+$/ && $step_ms > 0;
	my $stride = int($rate * (($profile->{'symbol_ms'} + $profile->{'gap_ms'}) / 1000));
	return { ok => 0, error => 'stride' } unless $stride > 0;
	my $preamble = $profile->{'preamble'} || [];
	return { ok => 0, error => 'preamble' } unless @{$preamble};
	# The samples a preamble needs; a capture shorter than this cannot hold one.
	my $samples = int(length($pcm) / 2);
	my $last = $samples - $stride * scalar(@{$preamble});
	return { ok => 0, error => 'short' } if $last < 0;
	my $matches = sub {
		my ($ms, $search) = @_;
		my $offset = int($rate * $ms / 1000);
		return undef if $offset < 0 || $offset > $last;
		for my $i (0 .. $#{$preamble}) {
			my $symbol = &chirp_transport_symbol_at($pcm, $profile, $offset + $i * $stride, $ratio, $search);
			return undef if !defined $symbol || $symbol != $preamble->[$i];
		}
		return $offset;
	};
	# The strongest preamble wins: a window sitting a few milliseconds off the
	# burst still sees the right tones, but with less energy, so summing the
	# winning tone's power over the four preamble symbols centres it without
	# decoding the whole frame for every candidate.
	my $score = sub {
		my ($offset) = @_;
		my $total = 0;
		for my $i (0 .. $#{$preamble}) {
			my $power = &_chirp_symbol_powers($pcm, $profile, $offset + $i * $stride);
			return 0 unless $power;
			my $max = 0;
			foreach my $v (@{$power}) { $max = $v if $v > $max; }
			$total += $max;
		}
		return $total;
	};
	my @found;
	for (my $ms = $from_ms; $ms <= $to_ms; $ms += $step_ms) {
		my $offset = $matches->($ms, $search_ms);
		push @found, [ $ms, $offset, $score->($offset) ] if defined $offset;
		last if @found >= 32;
	}
	return { ok => 0, error => 'not found' } unless @found;
	my $pick;
	foreach my $cand (@found) {
		if (!$pick || $cand->[2] > $pick->[2]) { $pick = $cand; }
	}
	# Refine the winner to 1 ms; a coarse 4 ms step can sit on either side of
	# the true start, and the decoder re-centres each symbol from there.
	if ($step_ms > 1) {
		my $best_ms = $pick->[0];
		for my $ms ($best_ms - $step_ms + 1 .. $best_ms + $step_ms - 1) {
			next if $ms < $from_ms || $ms > $to_ms || $ms == $best_ms;
			my $offset = $matches->($ms, 0);
			next unless defined $offset;
			my $power = $score->($offset);
			if ($power > $pick->[2]) {
				$pick = [ $ms, $offset, $power ];
			}
		}
	}
	my $decoded = &chirp_transport_decode($pcm, $profile,
		{ start => $pick->[1], search_ms => $decode_search });
	return { ok => 0, error => 'not found' } unless $decoded->{'ok'};
	my $quality = &_chirp_transport_frame_quality($pcm, $profile, $pick->[1], $decoded->{'length'});
	my $level = &_chirp_transport_level($pcm, $profile, $pick->[1], $decoded->{'symbols'});
	$decoded->{'offset_ms'} = $pick->[0];
	$decoded->{'quality'} = $quality;
	$decoded->{'level_peak'} = $level->{'peak'};
	$decoded->{'level_rms'} = $level->{'rms'};
	return $decoded;
}

1;
