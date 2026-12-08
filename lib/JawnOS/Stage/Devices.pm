package JawnOS::Stage::Devices;

# Stage's first device registry: the controllable things a scene names.
#
# The roadmap (3.2, 10.1) proposes a `stage_device` table. This is the first
# cut, kept beside the scene/mode/run collections as one JSON value on the
# settings table:
#
#   app => 'stage', setting => 'stage_device', device => 'all'
#
# Definitions are house-wide, exactly like scenes and modes. The public API is
# table-shaped (`stage_device_list/get/save`) so the later migration can replace
# the storage under it without changing a caller.
#
# A device record is:
#
#   { uuid, name, room, kind, driver, host, address, credentials_ref,
#     capabilities => [ ... ], state => { ... }, state_scope, position }
#
# `kind` is a label from the closed list below; `driver` names how to talk to
# it. `capabilities` is the closed vocabulary a scene may use: a scene that
# names a capability the device does not declare is refused by the driver, not
# guessed. `credentials_ref` is a reference only - the secret lives in the
# Security app / .secrets, never in this record.
#
# There is deliberately no seed and no fake hardware. An empty registry is a
# valid registry; the page says "No devices yet" rather than inventing a TV.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);

my $SETTING = 'stage_device';

# The closed vocabularies this slice understands. A device may be registered
# with a driver that is not implemented yet (network, pin, DMX); the driver
# contract returns `unsupported` when a scene reaches it.
my %DEVICE_KIND = map { $_ => 1 } qw(
	receiver tv screen amp speaker lights player ir-blaster relay dmx-node
);
my %DEVICE_DRIVER = map { $_ => 1 } qw(
	ir sound pin relay pwm network music video light cec
);

# A Sound device's `sound_kind` names which side of the machine's audio it is:
# an output sink by default, or an input source. Anything else is refused.
sub _sound_kind {
	my ($kind) = @_;
	return '' if !defined $kind || ref $kind;
	my $norm = eval { &subs::sound_kind_normalize($kind) };
	return $norm if defined $norm && !ref $norm && length $norm;
	my $text = lc _text($kind);
	return 'output' if $text =~ /^(?:output|sink|speaker|out)$/;
	return 'input'  if $text =~ /^(?:input|source|microphone|mic|in)$/;
	return '';
}

sub _raw {
	my ($device) = @_;
	$device = 'all' unless defined $device && length $device;
	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $SETTING,
			device  => $device,
		});
	};
	return (defined $raw && !ref $raw) ? "$raw" : '';
}

sub _list_from_raw {
	my ($raw) = @_;
	return [] unless defined $raw && length $raw;
	my $list = eval { decode_json($raw) };
	return [] unless ref $list eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{ $list } ];
}

sub _write {
	my ($list) = @_;
	my $ok = eval {
		&subs::setting_setter({
			app     => 'stage',
			setting => $SETTING,
			device  => 'all',
			value   => encode_json($list),
		});
		1;
	};
	return $ok ? 1 : 0;
}

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

# The house's name spelling, with a plain fallback so the registry still works
# in a bare process that has not loaded the domain formatter.
sub _key {
	my ($name) = @_;
	return '' if !defined $name || ref $name;
	my $key = eval { &subs::unformat_name($name) };
	return $key if defined $key && !ref $key;
	$name = "$name";
	$name =~ s/[\x00-\x1f\x7f]+//g;
	$name = lc $name;
	$name =~ s/\s+/_/g;
	$name =~ s/_+/_/g;
	$name =~ s/^_+|_+$//g;
	return $name;
}

sub _kind_key {
	my ($kind) = @_;
	$kind = _text($kind);
	return '' unless length $kind;
	$kind = lc $kind;
	$kind =~ s/[\s_]+/-/g;
	$kind =~ s/-+/-/g;
	$kind =~ s/^-+|-+$//g;
	return $kind;
}

sub _driver_key {
	return _kind_key(shift);
}

# A capability is a simple key. `house level` and `house_level` are one name.
sub _cap_key {
	return _key(shift);
}

sub _number {
	my ($value) = @_;
	return undef if !defined $value || ref $value;
	return undef unless "$value" =~ /^\s*[+-]?\d+\s*$/;
	return 0 + $value;
}

sub _tokens {
	my ($value) = @_;
	return grep { length } split /_+/, _key($value);
}

# The stored devices, in stored order. No seed: an absent row is an empty
# registry, which is a real answer, not an invitation to fake hardware.
sub stage_device_list {
	return _list_from_raw(_raw());
}

# Find one device by its stored name, optionally narrowed by room. The room
# spelling a person reads ("Living Room", "the living room") matches the stored
# key by its words, the same way the scene alias index matches a room.
sub stage_device_get {
	my ($name, $room) = @_;
	my $key = _key($name);
	return undef unless length $key;

	my @named = grep { _key($_->{'name'} // '') eq $key } @{ stage_device_list() };
	return undef unless @named;

	my $room_key = _key($room);
	return $named[0] unless length $room_key;

	my ($exact) = grep { _key($_->{'room'} // '') eq $room_key } @named;
	return $exact if $exact;

	my %query = map { $_ => 1 } _tokens($room_key);
	for my $row (@named) {
		my %have = map { $_ => 1 } _tokens(_key($row->{'room'} // ''));
		next unless %have;
		my $scene_subset = !grep { !$query{$_} } keys %have;
		my $query_subset = !grep { !$have{$_} } keys %query;
		return $row if $scene_subset || $query_subset;
	}
	return undef;
}

# Create or update one device, keyed by its name. A partial save keeps the
# fields it does not name, the same rule the scene store uses. An unknown field
# is kept (remotes, edt, chip_id and later driver data live there); the known
# fields are validated and normalized.
sub stage_device_save {
	my ($device) = @_;
	return { ok => 0, error => 'a device must be an object' }
		unless ref $device eq 'HASH';

	my $name = _key($device->{'name'} // '');
	return { ok => 0, error => 'a device needs a name' } unless length $name;

	my $list = stage_device_list();
	my ($row) = grep { _key($_->{'name'} // '') eq $name } @{ $list };
	my $is_new = $row ? 0 : 1;
	# Start from the stored row plus everything the caller named, then normalize
	# and validate the known fields below. That keeps a field this slice does not
	# know yet (remotes, edt, chip_id, a later driver's data) in step on both a
	# create and a partial update.
	my %merged = $row ? (%{ $row }, %{ $device }) : %{ $device };

	# kind
	if (exists $device->{'kind'} || $is_new) {
		my $kind = _kind_key(exists $device->{'kind'} ? $device->{'kind'} : $merged{'kind'});
		return { ok => 0, error => 'a device needs a kind' } unless length $kind;
		return { ok => 0, error => "unknown device kind '$kind'" }
			unless $DEVICE_KIND{$kind};
		$merged{'kind'} = $kind;
	}

	# driver
	if (exists $device->{'driver'} || $is_new) {
		my $driver = _driver_key(exists $device->{'driver'} ? $device->{'driver'} : $merged{'driver'});
		return { ok => 0, error => 'a device needs a driver' } unless length $driver;
		return { ok => 0, error => "unknown device driver '$driver'" }
			unless $DEVICE_DRIVER{$driver};
		$merged{'driver'} = $driver;
	}

	# room
	if (exists $device->{'room'}) {
		return { ok => 0, error => 'the room must be a name' }
			if ref $device->{'room'};
		$merged{'room'} = _key($device->{'room'});
	}
	elsif ($is_new) {
		$merged{'room'} = '';
	}

	# plain name fields; an empty value removes the field
	for my $field (qw(uuid host address credentials_ref edt chip_id)) {
		next unless exists $device->{$field};
		return { ok => 0, error => "the $field must be a name" }
			if ref $device->{$field};
		my $value = _text($device->{$field});
		if (length $value) { $merged{$field} = $value }
		else               { delete $merged{$field} }
	}

	# The Sound driver's side of the machine's audio. An absent field means the
	# output sink, so a plain amp needs no extra field.
	if (exists $device->{'sound_kind'}) {
		return { ok => 0, error => 'sound_kind must be a name' }
			if ref $device->{'sound_kind'};
		my $raw = _text($device->{'sound_kind'});
		if (length $raw) {
			my $sound_kind = _sound_kind($raw);
			return { ok => 0, error => "unknown sound_kind '$raw'" }
				unless length $sound_kind;
			$merged{'sound_kind'} = $sound_kind;
		}
		else {
			delete $merged{'sound_kind'};
		}
	}

	# capabilities: the closed vocabulary a scene may use
	if (exists $device->{'capabilities'}) {
		return { ok => 0, error => 'capabilities must be a list' }
			unless ref $device->{'capabilities'} eq 'ARRAY';
		my (@caps, %seen);
		for my $cap ( @{ $device->{'capabilities'} } ) {
			next if ref $cap;
			my $key = _cap_key($cap);
			next unless length $key;
			next if $seen{$key}++;
			push @caps, $key;
		}
		$merged{'capabilities'} = \@caps;
	}
	elsif ($is_new) {
		$merged{'capabilities'} = [];
	}

	# live state: kept with the definition, but a scene syncs the definition and
	# not the state (the roadmap's state_scope says whose state it is).
	if (exists $device->{'state'}) {
		return { ok => 0, error => 'state must be an object' }
			unless ref $device->{'state'} eq 'HASH';
		$merged{'state'} = { %{ $device->{'state'} } };
	}
	elsif ($is_new) {
		$merged{'state'} = {};
	}

	if (exists $device->{'state_scope'} || $is_new) {
		my $scope = lc _text(exists $device->{'state_scope'}
			? $device->{'state_scope'} : $merged{'state_scope'});
		$scope = 'host' unless length $scope;
		return { ok => 0, error => 'state_scope must be host or house' }
			unless $scope eq 'host' || $scope eq 'house';
		$merged{'state_scope'} = $scope;
	}

	if (exists $device->{'position'}) {
		my $position = _number($device->{'position'});
		return { ok => 0, error => 'position must be a number' }
			unless defined $position;
		$merged{'position'} = $position;
	}
	elsif ($is_new) {
		$merged{'position'} = scalar @{ $list };
	}

	# the IR driver's capability -> learned-remote map. Keys are capability
	# names; values are the remote names the board learned, kept exactly as the
	# person captured them.
	if (exists $device->{'remotes'}) {
		return { ok => 0, error => 'remotes must be an object' }
			unless ref $device->{'remotes'} eq 'HASH';
		my %remotes;
		for my $raw ( sort keys %{ $device->{'remotes'} } ) {
			my $cap = _cap_key($raw);
			next unless length $cap;
			my $value = $device->{'remotes'}{$raw};
			next if ref $value;
			my $remote = _text($value);
			$remotes{$cap} = $remote if length $remote;
		}
		$merged{'remotes'} = \%remotes;
	}

	if (exists $device->{'remote'}) {
		return { ok => 0, error => 'remote must be a name' }
			if ref $device->{'remote'};
		my $remote = _text($device->{'remote'});
		if (length $remote) { $merged{'remote'} = $remote }
		else                { delete $merged{'remote'} }
	}

	$merged{'name'} = $name;

	my $saved;
	if ($row) {
		%{ $row } = %merged;
		$saved = $row;
	}
	else {
		push @{ $list }, \%merged;
		$saved = $list->[-1];
	}

	return { ok => 0, error => 'the device could not be saved' }
		unless _write($list);
	return { ok => 1, device => $saved, count => scalar @{ $list } };
}

1;
