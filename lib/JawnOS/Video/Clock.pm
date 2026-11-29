package JawnOS::Video::Clock;

# The audio engine is the video worker's master clock (docs/video-engine.md
# §4.3). This module is the pure part of the feed: it reads a sample out of an
# audio status reply and spells the video engine's `clock` command. It owns no
# socket and starts nothing, so the supervisor's loop and a test can both use
# it without a device.
#
# The audio transport's status reports `position` in seconds on the song
# timeline and `rate` in Hz (engine/src/socket.rs
# `TransportSession::fragment`, backed by the audio thread's
# `TransportControl::position`). A reply may also carry an explicit sample, and
# a take's status carries the running transport as a nested object; both shapes
# are read here.

use strict;
use warnings;

# Used only when a reply names no rate at all. It is the video worker's own
# default (engine/crates/jawn-video/src/serve.rs DEFAULT_MASTER_RATE).
our $DEFAULT_RATE = 48_000;

# ($sample, $rate) from one audio status reply, or an empty list when the reply
# names no usable position. A non-hash, a negative or non-integer sample, and a
# seconds field that is not a non-negative number all mean "no clock": the
# caller then asks the worker to fall back to its wall deadline.
sub clock_sample {
	my ($reply) = @_;
	return () unless ref $reply eq 'HASH';

	# A take's status carries the running transport beside it; that object is
	# the one with the position. The transport's own status is the reply itself.
	my $object = ref $reply->{'transport'} eq 'HASH' ? $reply->{'transport'} : $reply;
	my $rate = _rate($object->{'rate'});
	$rate = _rate($reply->{'rate'}) unless defined $rate;

	for my $key (qw(master_sample position_samples position_frames)) {
		my $value = $object->{$key};
		next unless _sample($value);
		return ($value + 0, $rate // $DEFAULT_RATE);
	}

	my $position = $object->{'position'};
	if (_seconds($position)) {
		my $hz = $rate // $DEFAULT_RATE;
		return (int($position * $hz + 0.5), $hz);
	}

	return ();
}

# The video engine's clock command: the sample and the rate it is counted at,
# or the clear form when no sample is defined. The clear form is the action
# alone: the engine treats an absent `master_sample` as "fall back to wall".
sub clock_command {
	my ($sample, $rate) = @_;
	return { cmd => 'video', action => 'clock' } unless _sample($sample);
	my $hz = _rate($rate) // $DEFAULT_RATE;
	return {
		cmd           => 'video',
		action        => 'clock',
		master_sample => int($sample),
		rate          => $hz,
	};
}

# A sample is a non-negative integer. The engine reports one from a u64, and a
# caller here has no use for a fraction.
sub _sample {
	my ($value) = @_;
	return defined $value && !ref $value && $value =~ /\A(?:0|[1-9][0-9]*)\z/;
}

# Seconds on the song timeline: non-negative, with an optional fraction. A
# leading `+` and an exponent are JSON-legal but not something this engine
# writes, and refusing them keeps a hand-built line from meaning something odd.
sub _seconds {
	my ($value) = @_;
	return defined $value && !ref $value
		&& $value =~ /\A(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)\z/;
}

sub _rate {
	my ($value) = @_;
	return undef unless defined $value && !ref $value
		&& $value =~ /\A[0-9]+\z/ && $value > 0;
	return $value + 0;
}

1;
