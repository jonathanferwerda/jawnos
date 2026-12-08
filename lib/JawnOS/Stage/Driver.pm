package JawnOS::Stage::Driver;

# Stage's closed driver contract and this slice's one real driver: IR.
#
# A scene step names a device and a capability, never a protocol:
#
#   { type => 'device' | 'ir' | 'pin',
#     device => 'living-room-tv',
#     set    => { power => 'on' } }
#
# The resolver calls stage_apply_step() from the runner. It looks the device up
# in JawnOS::Stage::Devices, checks that the capability is declared, maps the
# capability (and, when needed, its value) to a learned remote name, and asks
# the board to replay that remote through subs::remote_send().
#
# IR is one-way: a successful send is reported as applied => 1 and assumed => 1.
# The driver never claims the device reached the requested state. A missing
# device, an undeclared capability, a missing learned remote or a send the
# board did not confirm returns ok => 0 with a named error.
#
# Only the IR driver is implemented. A device may be registered with network,
# pin, relay, PWM, music, video, light or CEC, but a step that reaches one of
# those returns unsupported rather than pretending to run it. The driver name
# is the closed vocabulary; a new protocol is code and follows the proposal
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
	my ($type, $device, $capability, $value, $remote, $applied_count, $error) = @_;
	$applied_count = 0 unless defined $applied_count && $applied_count > 0;
	return {
		type       => 'device',
		step_type  => $type,
		ok         => 0,
		applied    => $applied_count,
		assumed    => $applied_count ? 1 : 0,
		skipped    => 0,
		device     => $device,
		capability => $capability,
		value      => $value,
		remote     => $remote,
		driver     => 'ir',
		error      => $error,
		speech     => $error,
	};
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
