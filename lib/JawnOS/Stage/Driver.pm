package JawnOS::Stage::Driver;

# Stage's closed driver contract and its real drivers: IR and sound.
#
# A scene step names a device and a capability, never a protocol:
#
#   { type => 'device' | 'ir' | 'pin',
#     device => 'living-room-tv',
#     set    => { power => 'on' } }
#
# The resolver calls stage_apply_step() from the runner. It looks the device up
# in JawnOS::Stage::Devices and dispatches on the device's `driver`:
#
#   ir     map the capability (and, when needed, its value) to a learned remote
#          name and ask the board to replay it through subs::remote_send().
#   sound  a machine's Sound output/input: volume and mute through the Sound
#          app's own writers, subs::sound_set() and subs::sound_mute().
#
# IR is one-way: a successful send is reported as applied => 1 and assumed => 1.
# The driver never claims the device reached the requested state. Sound is
# two-way: a successful write is applied => 1 and assumed => 0. A missing
# device, an undeclared capability, a missing address or a writer that refused
# returns ok => 0 with a named error.
#
# Only the IR and sound drivers are implemented. A device may be registered with
# network, pin, relay, PWM, music, video, light or CEC, but a step that reaches
# one of those returns unsupported rather than pretending to run it. The driver
# name is the closed vocabulary; a new protocol is code and follows the proposal
# path, not a scene write.

use strict;
use warnings;

require JawnOS::Stage::Devices;

my %STEP_TYPE = map { $_ => 1 } qw(device ir pin);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _key {
	my ($name) = @_;
	return '' if !defined $name || ref $name;
	my $key = eval { &subs::unformat_name($name) };
	return $key if defined $key && !ref $key;
	$name = "$name";
	$name = lc $name;
	$name =~ s/\s+/_/g;
	$name =~ s/_+/_/g;
	$name =~ s/^_+|_+$//g;
	return $name;
}

sub _driver_key {
	my ($driver) = @_;
	$driver = _text($driver);
	return '' unless length $driver;
	$driver = lc $driver;
	$driver =~ s/[\s_]+/-/g;
	$driver =~ s/-+/-/g;
	$driver =~ s/^-+|-+$//g;
	return $driver;
}

# The learned remote that carries a capability. A device may carry a `remotes`
# hash keyed by the capability (`power`) or by the capability and value
# (`input_hdmi1`), and may name one default `remote` for every capability. The
# `ir` capability's own value is a remote name, the roadmap's escape hatch.
sub _learned_remote {
	my ($device, $capability, $value) = @_;
	my $remotes = ref $device->{'remotes'} eq 'HASH' ? $device->{'remotes'} : {};
	my $value_key = _key($value);

	my @want = ($capability);
	push @want, $capability . '_' . $value_key if length $value_key;
	push @want, $capability . ':' . $value_key if length $value_key;

	for my $want (@want) {
		my $remote = $remotes->{$want};
		return _text($remote) if defined $remote && !ref $remote && length _text($remote);
	}

	# A hand-edited or older row may not use the stored key spelling.
	for my $raw ( sort keys %{ $remotes } ) {
		my $key = _key($raw);
		next unless grep { $_ eq $key } @want;
		my $remote = $remotes->{$raw};
		return _text($remote) if defined $remote && !ref $remote && length _text($remote);
	}

	return _text($value) if $capability eq 'ir';

	my $default = _text($device->{'remote'});
	return $default if length $default;
	return '';
}

sub _fail {
	my ($type, $device, $capability, $value, $remote, $applied_count, $error, $driver) = @_;
	$applied_count = 0 unless defined $applied_count && $applied_count > 0;
	$driver = 'ir' unless defined $driver && length $driver;
	return {
		type       => 'device',
		step_type  => $type,
		ok         => 0,
		applied    => $applied_count,
		assumed    => ($driver eq 'ir' && $applied_count) ? 1 : 0,
		skipped    => 0,
		device     => $device,
		capability => $capability,
		value      => $value,
		remote     => $remote,
		driver     => $driver,
		error      => $error,
		speech     => $error,
	};
}

# The Sound app reads a device `sound_kind`: an output sink by default, or an
# input source. Anything else is refused rather than guessed.
sub _sound_kind {
	my ($device) = @_;
	my $raw = _text($device->{'sound_kind'});
	return 'output' unless length $raw;
	my $kind = eval { &subs::sound_kind_normalize($raw) };
	return $kind if defined $kind && !ref $kind && length $kind;
	$raw = lc $raw;
	return 'output' if $raw =~ /^(?:output|sink|speaker|out)$/;
	return 'input'  if $raw =~ /^(?:input|source|microphone|mic|in)$/;
	return '';
}

# One sound step. The device's `address` is the Sound output id (or input id
# when `sound_kind` is input). Volume and mute go through Sound's own writers;
# a mode is recorded but not mapped to a DSP preset yet.
sub _sound_step {
	my ($type, $device, $step) = @_;
	my $stored_name = _text($device->{'name'});
	my $address = _text($device->{'address'});
	my $sound_kind = _sound_kind($device);
	return _fail($type, $stored_name, '', '', '', undef,
		"device '$stored_name' names an unknown sound_kind", 'sound')
		unless length $sound_kind;

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef,
		'the step names no capability', 'sound')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my (@applied, @recorded);
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				scalar @applied,
				"device '$stored_name' does not declare capability '$capability'", 'sound');
		}

		my $value = _text($set->{$raw_cap});

		if ($capability eq 'mode') {
			push @recorded, { capability => 'mode', value => $value };
			next;
		}

		if ($capability ne 'volume' && $capability ne 'mute') {
			my %result = %{ _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"the sound driver does not implement capability '$capability' on device '$stored_name'",
				'sound') };
			$result{'unsupported'} = 1;
			return \%result;
		}

		unless (length $address) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"device '$stored_name' names no address for the sound driver", 'sound');
		}

		my $reply;
		if ($capability eq 'volume') {
			$reply = eval { &subs::sound_set($sound_kind, $address, $value) };
		}
		else {
			$reply = eval { &subs::sound_mute($sound_kind, $address, $value) };
		}
		if (my $error = $@) {
			$error =~ s/\s+\z//;
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, "the Sound app failed: $error", 'sound');
		}
		unless (ref $reply eq 'HASH') {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, 'the Sound app did not answer', 'sound');
		}
		unless ($reply->{'ok'}) {
			my $error = _text($reply->{'error'})
				|| "the Sound app refused to set $capability on '$stored_name'";
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, $error, 'sound');
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			sound_kind => $sound_kind,
			address    => $address,
		};
	}

	my $mode_speech = @recorded
		? 'the mode' . (length $recorded[0]{'value'} ? " '$recorded[0]{'value'}'" : '')
			. ' is recorded; no DSP mapping exists yet'
		: '';

	unless (@applied || @recorded) {
		return _fail($type, $stored_name, '', '', '', undef,
			'the step names no capability', 'sound');
	}

	unless (@applied) {
		my $first = $recorded[0];
		my %result = (
			type       => 'device',
			step_type  => $type,
			ok         => 1,
			applied    => 0,
			assumed    => 0,
			skipped    => 1,
			device     => $stored_name,
			capability => 'mode',
			value      => $first ? $first->{'value'} : '',
			mode       => $first ? $first->{'value'} : '',
			sound_kind => $sound_kind,
			recorded   => [ @recorded ],
			driver     => 'sound',
			speech     => "the mode" . ($first && length $first->{'value'}
				? " '$first->{'value'}'" : '')
				. " is recorded for '$stored_name'; no DSP mapping exists yet",
		);
		$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
		return \%result;
	}

	my @phrase = map {
		$_->{'capability'} eq 'mute'
			? "mute $_->{'value'}"
			: "volume to $_->{'value'}"
	} @applied;
	my $speech = "set '$stored_name' " . join(', ', @phrase) . ' through Sound';
	$speech .= "; $mode_speech" if length $mode_speech;

	my $first = $applied[0];
	my %result = (
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => 0,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		sound_kind   => $sound_kind,
		address      => $address,
		capabilities => [ @applied ],
		driver       => 'sound',
		speech       => $speech,
	);
	$result{'recorded'} = [ @recorded ] if @recorded;
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	return \%result;
}

# Apply one step. The signature is fixed for the resolver:
#   stage_apply_step($c, $step, $opts)
# `$opts` may carry `room` to narrow the device lookup. The return shape is the
# per-step result the runner records and the console/Guide speak.
sub stage_apply_step {
	my ($c, $step, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$step = {} unless ref $step eq 'HASH';

	my $type = lc _text($step->{'type'});
	$type = 'device' unless length $type;
	if (!$STEP_TYPE{$type}) {
		my $error = "unsupported step type '$type'";
		return {
			type => 'device', step_type => $type, ok => 0, applied => 0,
			skipped => 0, unsupported => 1, error => $error, speech => $error,
		};
	}

	my $name = _text($step->{'device'});
	return _fail($type, '', '', '', '', undef, 'the step names no device')
		unless length $name;

	my $room = _text($step->{'room'});
	$room = _text($opts->{'room'}) unless length $room;
	my $device = JawnOS::Stage::Devices::stage_device_get($name, $room);
	unless ($device) {
		my $error = length $room
			? "no device named '$name' in '$room'"
			: "no device named '$name'";
		return _fail($type, $name, '', '', '', undef, $error);
	}

	my $stored_name = _text($device->{'name'}) || $name;
	my $driver = _driver_key($device->{'driver'});
	$driver = 'ir' unless length $driver;
	return _sound_step($type, $device, $step) if $driver eq 'sound';
	if ($driver ne 'ir') {
		my $error = "the '$driver' driver is not implemented";
		return {
			type => 'device', step_type => $type, ok => 0, applied => 0,
			skipped => 0, unsupported => 1, device => $stored_name,
			driver => $driver, error => $error, speech => $error,
		};
	}

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef, 'the step names no capability')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my $edt = _text($device->{'edt'}) || 'microcontroller';
	my $chip_id = _text($device->{'chip_id'}) || _text($device->{'address'});
	my @applied;

	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				scalar @applied, "device '$stored_name' does not declare capability '$capability'");
		}

		my $value = _text($set->{$raw_cap});
		my $remote = _learned_remote($device, $capability, $value);
		unless (length $remote) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, "no learned remote for capability '$capability' on device '$stored_name'");
		}

		unless (length $chip_id) {
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, "device '$stored_name' names no board chip for the IR driver");
		}

		my $reply = eval {
			&subs::remote_send({
				edt     => $edt,
				chip_id => $chip_id,
				name    => $remote,
			});
		};
		if ($@) {
			my $error = "the IR sender failed: $@";
			$error =~ s/\s+\z//;
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, $error);
		}
		unless (ref $reply eq 'HASH') {
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, 'the IR sender did not answer');
		}
		unless ($reply->{'ok'}) {
			my $error = _text($reply->{'error'}) || "the IR sender refused '$remote'";
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, $error);
		}
		unless ($reply->{'sent'}) {
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, "the remote '$remote' was not sent");
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			remote     => $remote,
		};
	}

	my $first = $applied[0];
	my $speech = @applied == 1
		? "sent '$first->{'remote'}' to '$stored_name' (one-way, so assumed)"
		: 'sent ' . join(', ', map { "'$_->{'remote'}'" } @applied)
			. " to '$stored_name' (one-way, so assumed)";

	return {
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => 1,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		remote       => $first->{'remote'},
		capabilities => [ @applied ],
		driver       => 'ir',
		host         => _text($device->{'host'}),
		chip_id      => $chip_id,
		speech       => $speech,
	};
}

1;
