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

our %CHIRP_TRANSPORT = (
	ultrasonic => {
		rate      => 48000,
		tones     => [ 18500, 19000, 19500, 20000 ],
		symbol_ms => 20,
		gap_ms    => 5,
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

sub chirp_transport_tone_power {
	my ($samples, $rate, $freq) = @_;
	my $n = ref $samples eq 'ARRAY' ? scalar @{$samples} : 0;
	return 0 unless $n > 1 && $rate > 0;
	my $k = int(0.5 + $n * $freq / $rate);
	my $w = 2 * pi * $k / $n;
	my $c = 2 * cos($w);
	my ($s1, $s2) = (0, 0);
	for my $i (0 .. $n - 1) {
		my $hann = 0.5 - 0.5 * cos(2 * pi * $i / ($n - 1));
		my $s0 = $samples->[$i] * $hann + $c * $s1 - $s2;
		$s2 = $s1;
		$s1 = $s0;
	}
	return $s1 * $s1 + $s2 * $s2 - $c * $s1 * $s2;
}

sub chirp_transport_symbol_at {
	my ($pcm, $profile, $offset) = @_;
	return undef unless ref $profile eq 'HASH' && defined $pcm;
	my $rate = $profile->{'rate'} + 0;
	my $n = int($rate * $profile->{'symbol_ms'} / 1000);
	return undef if $offset < 0 || length($pcm) < ($offset + $n) * 2;
	my @samples = unpack('s<*', substr($pcm, $offset * 2, $n * 2));
	my ($best, $best_i) = (-1, 0);
	my $tones = $profile->{'tones'};
	for my $i (0 .. $#{$tones}) {
		my $power = &chirp_transport_tone_power(\@samples, $rate, $tones->[$i]);
		if ($power > $best) {
			$best = $power;
			$best_i = $i;
		}
	}
	return $best_i;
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
	my $preamble = $profile->{'preamble'} || [];
	for my $i (0 .. $#{$preamble}) {
		my $symbol = &chirp_transport_symbol_at($pcm, $profile, $start + $i * $stride);
		return { ok => 0, error => 'preamble' }
			unless defined $symbol && $symbol == $preamble->[$i];
	}
	my $pos = $start + scalar(@{$preamble}) * $stride;
	my $read_byte = sub {
		my ($at) = @_;
		my $value = 0;
		for my $i (0 .. 3) {
			my $symbol = &chirp_transport_symbol_at($pcm, $profile, $at + $i * $stride);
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

1;
