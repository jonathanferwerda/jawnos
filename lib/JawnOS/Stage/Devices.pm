package JawnOS::Stage::Devices;

# Stage's device registry: the controllable things a scene names.
#
# This began as one JSON value on the settings table (`app => 'stage',
# setting => 'stage_device', device => 'all') and now lives in the `stage_device`
# table. The public API is unchanged and still table-shaped:
#
#   stage_device_list/get/save/delete
#
# Definitions are house-wide, exactly like scenes and modes. A device record is:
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
# The JSON payload is authoritative for every field without a column, so a
# driver this slice does not know (`remotes`, `edt`, `chip_id`, `sound_kind`, and
# the network driver's `protocol`/`commands`/`headers`) survives a save and a
# read untouched. The scalar columns carry the indexed keys, the stored order,
# the version and the sync pair.
#
# There is deliberately no seed and no fake hardware. An empty registry is a
# valid registry; the page says "No devices yet" rather than inventing a TV.
#
# A delete writes a durable `single` tombstone before the row goes (devices have
# no seed, so the row is the only identity), and a second delete is idempotent.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);

require JawnOS::Stage::Store;

my $SETTING = 'stage_device';

# The table this module owns. It is created lazily and idempotently so a script
# or a test that calls the store before the boot migration still works; the same
# statements live in database/schema.sql and Domain::Migrations.
my @SCHEMA = (
	'CREATE TABLE IF NOT EXISTS stage_device (
		uuid VARCHAR(255) unique,
		name VARCHAR(255),
		room VARCHAR(255),
		kind VARCHAR(25),
		driver VARCHAR(25),
		payload LONGTEXT,
		position INTEGER,
		version INTEGER,
		updated VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_stage_device ON stage_device (name, room)',
	'CREATE INDEX IF NOT EXISTS idx2_stage_device ON stage_device (name)',
);

my $SCHEMA_READY = 0;

sub _ensure_schema {
	return 1 if $SCHEMA_READY;
	my $ok = 1;
	for my $sql (@SCHEMA) {
		my $ran = eval { &subs::db_query($sql); 1 };
		$ok = 0 unless $ran;
	}
	$SCHEMA_READY = 1 if $ok;
	return $ok;
}

# The closed vocabularies this slice understands. A device may be registered
# with a driver that is not implemented yet (network, pin, DMX); the driver
# contract returns `unsupported` when a scene reaches it.
my %DEVICE_KIND = map { $_ => 1 } qw(
	receiver tv screen amp speaker lights player ir-blaster relay dmx-node heat-pump
);
my %DEVICE_DRIVER = map { $_ => 1 } qw(
	ir sound pin relay pwm network music video light cec
);

# Who owns a mode's DSP on a device. `none` (the default) records the mode and
# changes nothing; `engine` lets the JawnOS audio engine's master rack apply the
# mode's tone/dynamics (JawnOS::Stage::Dsp); `receiver` maps the mode to the
# device's own preset name and sends it through the network driver.
my %DSP_OWNER = map { $_ => 1 } qw(none engine receiver);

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

# ---------------------------------------------------------------- small helpers

sub _now {
	my $now = eval { &subs::rightNow() };
	return defined $now && !ref $now ? $now : time() * 1000;
}

sub _decode_hash {
	my ($raw) = @_;
	return {} unless defined $raw && !ref $raw && length $raw;
	my $hash = eval { decode_json($raw) };
	return ref $hash eq 'HASH' ? $hash : {};
}

sub _decode_list {
	my ($raw) = @_;
	return [] unless defined $raw && !ref $raw && length $raw;
	my $list = eval { decode_json($raw) };
	return [] unless ref $list eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{ $list } ];
}

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _uuid {
	my $uuid = eval { &subs::random_string_creator(15) };
	return defined $uuid && !ref $uuid && length $uuid ? $uuid : sprintf('%015d', int(rand(1e15)));
}

# A delete writes a durable `single` tombstone before the row goes, so a peer
# that still holds it cannot hand it back; Manager::Part17 drops any row whose
# uuid such a tombstone names. The stored name in `additional` lets a read (and
# the one-time backfill) hide a row that has no uuid to match.
sub _stage_tombstones {
	my $rows = eval {
		&subs::db_query(
			q{select uuid, additional from sync_log where tbl = ? and coalesce(scope, '') = 'single'},
			'stage_device',
		)->hashes;
	} || [];
	my %deleted = (uuid => {}, name => {});
	for my $row ( @{ $rows } ) {
		next unless ref $row eq 'HASH';
		my $uuid = _text($row->{'uuid'});
		$deleted{'uuid'}{$uuid} = 1 if length $uuid;
		my $extra = eval { decode_json($row->{'additional'} // '') };
		next unless ref $extra eq 'HASH';
		my $name = _key($extra->{'name'} // '');
		$deleted{'name'}{$name} = 1 if length $name;
	}
	return \%deleted;
}

sub _stage_tombstone {
	my ($uuid, $name) = @_;
	return 0 unless defined $uuid && length $uuid;
	my $ok = eval {
		&subs::tombstone_writer({
			table      => 'stage_device',
			app        => 'stage',
			uuid       => $uuid,
			scope      => 'single',
			additional => { name => $name },
		});
		1;
	};
	return $ok ? 1 : 0;
}

# The old settings collection. It is read for the one-time backfill and never
# written or deleted, so a peer on the previous build keeps working.
sub _legacy_list {
	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $SETTING,
			device  => 'all',
		});
	};
	return _decode_list((defined $raw && !ref $raw) ? "$raw" : '');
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

# --------------------------------------------------------------- row mapping

# The stored device from a row: the JSON payload is authoritative for every
# field without a column (remotes, edt, chip_id, a later driver's protocol and
# commands), the scalar columns carry the indexed keys, the stored order and the
# version. `uuid`/`server_time`/`ost` are storage, not API; a caller-supplied
# `uuid` rides in the payload exactly as it was saved.
sub _device_from_row {
	my ($row) = @_;
	my $device = _decode_hash($row->{'payload'});
	$device->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
	$device->{'room'} = $row->{'room'} if defined $row->{'room'} && !ref $row->{'room'};
	$device->{'kind'} = $row->{'kind'} if defined $row->{'kind'} && length $row->{'kind'};
	$device->{'driver'} = $row->{'driver'} if defined $row->{'driver'} && length $row->{'driver'};
	$device->{'position'} = 0 + $row->{'position'} if defined $row->{'position'} && !ref $row->{'position'};
	$device->{'version'} = 0 + $row->{'version'} if defined $row->{'version'} && !ref $row->{'version'};
	$device->{'updated'} = $row->{'updated'} if defined $row->{'updated'} && length $row->{'updated'};
	return $device;
}

# The column values for a device. `position` is only set on an insert; an update
# keeps the stored order. `uuid` stays in the payload so a caller-supplied one is
# read back exactly; the row's own uuid is storage identity.
sub _device_row {
	my ($device, $position) = @_;
	my %payload = %{ $device };
	delete @payload{qw(name room kind driver position version updated server_time ost)};
	my %row = (
		name    => $device->{'name'},
		room    => (defined $device->{'room'} && !ref $device->{'room'}) ? $device->{'room'} : '',
		kind    => (defined $device->{'kind'} && !ref $device->{'kind'}) ? $device->{'kind'} : '',
		driver  => (defined $device->{'driver'} && !ref $device->{'driver'}) ? $device->{'driver'} : '',
		payload => encode_json(\%payload),
	);
	$row{'position'} = $position if defined $position;
	$row{'version'} = 0 + $device->{'version'} if defined $device->{'version'} && !ref $device->{'version'};
	$row{'updated'} = $device->{'updated'} if defined $device->{'updated'} && !ref $device->{'updated'} && length $device->{'updated'};
	return \%row;
}

sub _device_count {
	my $row = eval { &subs::db_query('select count(*) as c from stage_device')->hashes->[0] };
	return $row ? 0 + ($row->{'c'} || 0) : 0;
}

sub _device_insert {
	my ($device, $position) = @_;
	my $row = _device_row($device, $position);
	my $uuid = _text($device->{'uuid'});
	$row->{'uuid'} = $uuid if length $uuid;
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_insert('stage_device', $row) ? 1 : 0 } ? 1 : 0;
}

sub _device_update {
	my ($device, $name) = @_;
	my $row = _device_row($device, undef);
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_update('stage_device', $row, { name => $name }) ? 1 : 0 } ? 1 : 0;
}

sub _device_rows {
	my ($deleted) = @_;
	$deleted = _stage_tombstones() unless ref $deleted eq 'HASH';
	my $rows = eval { &subs::db_query('select * from stage_device order by position, rowid')->hashes } || [];
	my @devices;
	for my $row ( @{ $rows } ) {
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _text($row->{'uuid'}) };
		push @devices, _device_from_row($row);
	}
	return \@devices;
}

# Copy the old settings collection into the empty table once. It does not delete
# the settings row; a peer on the older build keeps reading and writing it.
sub _backfill_devices {
	return if _device_count() > 0;
	my $legacy = _legacy_list();
	return unless @{ $legacy };
	my $deleted = _stage_tombstones();
	my $next = 0;
	for my $device ( @{ $legacy } ) {
		next unless ref $device eq 'HASH';
		my $key = _key($device->{'name'} // '');
		next if length $key && $deleted->{'name'}{$key};
		my $position = _number($device->{'position'});
		$position = $next unless defined $position;
		$next++;
		_device_insert($device, $position);
	}
	return;
}

# ---------------------------------------------------------------- public API

# The stored devices, in stored order. No seed: an absent row is an empty
# registry, which is a real answer, not an invitation to fake hardware.
sub stage_device_list {
	_ensure_schema();
	_backfill_devices();
	return _device_rows();
}

# Find one device by its stored name, optionally narrowed by room. The room
# spelling a person reads ("Living Room", "the living room") matches the stored
# key by its words, the same way the scene alias index matches a room.
sub stage_device_get {
	my ($name, $room) = @_;
	my $key = _key($name);
	return undef unless length $key;

	my @named = grep { _device_name_matches($_, $key) } @{ stage_device_list() };
	return undef unless @named;

	my $room_key = _key($room);
	return $named[0] unless length $room_key;

	for my $row (@named) {
		return $row if JawnOS::Stage::Store::stage_room_match($row->{'room'} // '', $room_key);
	}
	return undef;
}

# A device answers to its stored name and to any alias it carries, the device
# counterpart to the scene alias index.
sub _device_name_matches {
	my ($device, $key) = @_;
	return 0 unless ref $device eq 'HASH' && length $key;
	return 1 if _key($device->{'name'} // '') eq $key;
	my $aliases = ref $device->{'aliases'} eq 'ARRAY' ? $device->{'aliases'} : [];
	for my $alias ( @{ $aliases } ) {
		next if ref $alias;
		return 1 if _key($alias) eq $key;
	}
	return 0;
}

# Delete one device by name (optionally narrowed by room) or by uuid. The row
# may predate the uuid column being written, so give it one before the tombstone
# names it. A second delete is idempotent (`deleted => 0`), not an error.
sub stage_device_delete {
	my ($spec) = @_;
	$spec = { name => $spec } unless ref $spec eq 'HASH';
	my $name = _key($spec->{'name'} // '');
	my $uuid = _text($spec->{'uuid'});
	my $room = _key($spec->{'room'} // '');
	return { ok => 0, error => 'a device delete needs a name or a uuid' }
		unless length $name || length $uuid;

	_ensure_schema();
	_backfill_devices();

	my $deleted = _stage_tombstones();
	my $rows = eval { &subs::db_query('select uuid, name, room, payload from stage_device order by position, rowid')->hashes } || [];
	my $row;
	for my $candidate ( @{ $rows } ) {
		next unless ref $candidate eq 'HASH';
		if (length $uuid) {
			next unless _text($candidate->{'uuid'}) eq $uuid;
		}
		else {
			next unless _device_name_matches(_device_from_row($candidate), $name);
			next if length $room && !JawnOS::Stage::Store::stage_room_match($candidate->{'room'} // '', $room);
		}
		$row = $candidate;
		last;
	}

	unless ($row) {
		my $held = (length $uuid && $deleted->{'uuid'}{$uuid})
			|| (length $name && $deleted->{'name'}{$name});
		return {
			ok => 1, deleted => 0, already => 1, table => 'stage_device',
			name => $name, uuid => $uuid, count => _device_count(),
		} if $held;
		return { ok => 0, error => length $uuid
			? 'no stored device has that uuid'
			: "no device named '$name'" };
	}

	my $target_name = _key($row->{'name'} // '');
	my $target_uuid = _text($row->{'uuid'});
	if (!length $target_uuid) {
		$target_uuid = _uuid();
		my $stamped = eval {
			&subs::db_update('stage_device', { uuid => $target_uuid }, { name => $row->{'name'} });
		};
		return { ok => 0, error => 'the device has no uuid to tombstone' }
			unless $stamped;
	}
	return { ok => 0, error => 'the delete could not be recorded for sync' }
		unless _stage_tombstone($target_uuid, $target_name);
	my $removed = eval { &subs::db_delete('stage_device', { uuid => $target_uuid }) };
	return { ok => 0, error => 'the device could not be deleted' } unless $removed;
	return {
		ok => 1, deleted => 1, table => 'stage_device',
		uuid => $target_uuid, name => $target_name, count => _device_count(),
	};
}

# Create or update one device, keyed by its name. A partial save keeps the
# fields it does not name, the same rule the scene store uses. An unknown field
# is kept (remotes, edt, chip_id and later driver data live there); the known
# fields are validated and normalized.
#
# A caller that names the `version` it last read is refused when the stored row
# has moved on (`ok => 0, stale => 1`); a caller that omits it keeps the old
# last-writer-wins behaviour. A new row starts at version 1.
sub stage_device_save {
	my ($device) = @_;
	return { ok => 0, error => 'a device must be an object' }
		unless ref $device eq 'HASH';

	my $name = _key($device->{'name'} // '');
	return { ok => 0, error => 'a device needs a name' } unless length $name;

	_ensure_schema();
	_backfill_devices();

	my $list = stage_device_list();
	my ($row) = grep { _key($_->{'name'} // '') eq $name } @{ $list };
	my $is_new = $row ? 0 : 1;

	if ($row && defined $device->{'version'} && !ref $device->{'version'}
		&& defined $row->{'version'} && !ref $row->{'version'}
		&& 0 + $device->{'version'} != 0 + $row->{'version'}) {
		return {
			ok      => 0,
			stale   => 1,
			error   => "device '$name' is at version " . (0 + $row->{'version'}),
			version => 0 + $row->{'version'},
			device  => $row,
		};
	}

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

	# dsp: who owns the mode's DSP. Absent on a new device is `none`, so a plain
	# device keeps the record-only behaviour. `receiver` maps the mode to the
	# device's own preset (below) and sends it through the network driver. The
	# field rides in the payload.
	if (exists $device->{'dsp'}) {
		return { ok => 0, error => 'dsp must be a name' }
			if ref $device->{'dsp'};
		my $raw = lc _text($device->{'dsp'});
		$raw = 'none' unless length $raw;
		return { ok => 0, error => "unknown dsp '$raw'" }
			unless $DSP_OWNER{$raw};
		$merged{'dsp'} = $raw;
	}
	elsif ($is_new) {
		$merged{'dsp'} = 'none';
	}

	# A board output: the pin number and the component it drives. A pin is the
	# board's 0..29 range, the same bound `board_pins_attach` enforces; the
	# component names what the board switches (a relay or an LED).
	if (exists $device->{'pin'}) {
		my $pin = _text($device->{'pin'});
		if (!length $pin) { delete $merged{'pin'} }
		else {
			return { ok => 0, error => 'pin must be a whole number from 0 to 29' }
				unless $pin =~ /^\d+$/ && $pin <= 29;
			$merged{'pin'} = 0 + $pin;
		}
	}
	if (exists $device->{'component'}) {
		return { ok => 0, error => 'component must be a name' }
			if ref $device->{'component'};
		my $component = lc _text($device->{'component'});
		if (!length $component) { delete $merged{'component'} }
		else {
			return { ok => 0, error => "unknown component '$component'" }
				unless $component =~ /^(?:relay|led|servo)$/;
			$merged{'component'} = $component;
		}
	}

	# A receiver's own DSP presets, keyed by the house mode. The key is the mode
	# (`movie`, `action`, ...); the value is the name the receiver uses, kept as
	# written because vendor spellings have spaces and capitals.
	if (exists $device->{'presets'}) {
		return { ok => 0, error => 'presets must be an object' }
			unless ref $device->{'presets'} eq 'HASH';
		my %presets;
		for my $raw ( sort keys %{ $device->{'presets'} } ) {
			my $mode = _key($raw);
			next unless length $mode;
			my $value = $device->{'presets'}{$raw};
			next if ref $value;
			my $preset = _text($value);
			$presets{$mode} = $preset if length $preset;
		}
		$merged{'presets'} = \%presets;
	}
	if (($merged{'dsp'} // '') eq 'receiver') {
		return { ok => 0, error => 'dsp receiver needs a network driver' }
			unless ($merged{'driver'} // '') eq 'network';
		return { ok => 0, error => 'dsp receiver needs a presets map' }
			unless ref $merged{'presets'} eq 'HASH' && scalar keys %{ $merged{'presets'} };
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

	# aliases: other names a person may call the device ("the TV"), the device
	# counterpart to the scene aliases. Stored in the house spelling.
	if (exists $device->{'aliases'}) {
		return { ok => 0, error => 'aliases must be a list' }
			unless ref $device->{'aliases'} eq 'ARRAY';
		my (@aliases, %seen);
		for my $raw ( @{ $device->{'aliases'} } ) {
			next if ref $raw;
			my $alias = _key($raw);
			next unless length $alias;
			next if $seen{$alias}++;
			push @aliases, $alias;
		}
		$merged{'aliases'} = \@aliases;
	}
	elsif ($is_new) {
		$merged{'aliases'} = [];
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
		$merged{'version'} = 0 + ($row->{'version'} // 0) + 1;
		$merged{'updated'} = _now();
		%{ $row } = %merged;
		$saved = $row;
		return { ok => 0, error => 'the device could not be saved' }
			unless _device_update($saved, $name);
	}
	else {
		$merged{'version'} = 1;
		$merged{'updated'} = _now();
		return { ok => 0, error => 'the device could not be saved' }
			unless _device_insert(\%merged, scalar @{ $list });
		$saved = \%merged;
	}

	return { ok => 1, device => $saved, count => scalar @{ $list } + ($row ? 0 : 1) };
}

1;
