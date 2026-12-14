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
#
# The position is where the transport has *written*, which is ahead of what a
# listener hears by the output device's own queue. `clock_sample` subtracts
# that: `buffer + period` when the status carries them, or an explicit
# `latency_frames`/`latency_ms` when the audio engine reports one. An engine
# that later inserts audio effects of its own reports their latency in the same
# field, so the picture stays with the sound through an audio pedal chain too.
# A missing latency is zero, which is the old behaviour.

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

	my ($sample, $hz);
	for my $key (qw(master_sample position_samples position_frames)) {
		my $value = $object->{$key};
		next unless _sample($value);
		($sample, $hz) = ($value + 0, $rate // $DEFAULT_RATE);
		last;
	}
	if (!defined $sample) {
		my $position = $object->{'position'};
		return () unless _seconds($position);
		$hz = $rate // $DEFAULT_RATE;
		$sample = int($position * $hz + 0.5);
	}

	# Follow what is heard, not what has been written: the device queue (and,
	# later, an audio insert chain) is already ahead of the speaker.
	my $latency = _output_latency($object, $reply, $hz);
	$sample = $sample > $latency ? $sample - $latency : 0;
	return ($sample, $hz);
}

# Frames the audio output is already ahead of the speaker, or zero.
#
# An explicit `latency_frames` on the transport object or its wrapper wins; an
# explicit `latency_ms` is converted at the status rate. With neither, the
# device's `buffer` plus `period` (both in frames) is the queue the engine just
# filled. A malformed or negative value is ignored rather than trusted.
sub _output_latency {
	my ($object, $reply, $rate) = @_;
	for my $source ($object, $reply) {
		my $frames = $source->{'latency_frames'};
		return $frames + 0 if _sample($frames);
		my $ms = $source->{'latency_ms'};
		if (_seconds($ms)) {
			my $hz = $rate // $DEFAULT_RATE;
			return int($ms / 1000 * $hz + 0.5);
		}
	}
	my $buffer = $object->{'buffer'};
	my $period = $object->{'period'};
	if (_sample($buffer) && _sample($period)) {
		return $buffer + $period;
	}
	return 0;
}

# What the supervisor should send this poll. `$audio_reply` is the audio
# transport status (or undef), `$video_reply` the video status (or undef), and
# `$last` the previous sent state ('' | 'clock' | 'clear'). The reply is
# `{ send => 'clock'|'clear'|'skip', command => {...} }`.
#
# A Music stream that still muxes its own audio (the browser path) owns the
# clock in wall mode: neither a sample nor a clear is ours to send. A stream
# whose plan says `mux_audio: false` has handed its sound to jawn-audio, and a
# non-stream program follows the audio transport as before. With no playing
# sample, one clear is enough; a later poll that still has none skips.
sub clock_feed {
	my ($audio_reply, $video_reply, $last) = @_;
	my ($sample, $rate);
	if (ref $audio_reply eq 'HASH'
		&& ref $audio_reply->{'transport'} eq 'HASH'
		&& ($audio_reply->{'transport'}{'state'} // '') eq 'playing') {
		($sample, $rate) = clock_sample($audio_reply);
	}

	# A status that cannot be read is not a stream sink: the clock behaves as
	# it did before the stream check. Only an explicit `mux_audio: false` on a
	# stream marks a program the audio engine is driving; a missing field (an
	# older engine) keeps the old browser-owned behaviour.
	if (ref $video_reply eq 'HASH' && $video_reply->{'ok'}) {
		my $stream = 0;
		if (ref $video_reply->{'sinks'} eq 'ARRAY') {
			for my $sink (@{ $video_reply->{'sinks'} }) {
				next unless ref $sink eq 'HASH';
				$stream = 1 if ($sink->{'name'} // '') eq 'stream';
			}
		}
		my $video_only = exists $video_reply->{'mux_audio'}
			&& !$video_reply->{'mux_audio'};
		return { send => 'skip' } if $stream && !$video_only;
	}

	unless (defined $sample) {
		return { send => 'skip' } if ($last // '') eq 'clear';
		return { send => 'clear', command => clock_command() };
	}
	return { send => 'clock', command => clock_command($sample, $rate) };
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
