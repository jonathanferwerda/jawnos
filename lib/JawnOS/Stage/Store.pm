package JawnOS::Stage::Store;

# Stage's store: scenes, modes and runs kept in real tables.
#
# This began as three JSON collections on the settings table (docs/stage-roadmap.md
# §10.1 allowed that first cut) and was migrated to `stage_scene`, `stage_mode` and
# `stage_run` without changing a single caller. The device registry
# (JawnOS::Stage::Devices) owns the same-shaped `stage_device` table; its schema
# lives here too so the lazy create covers every Stage table in one place. The
# public API is still `stage_scene_list/get/save`, `stage_mode_list/get/save`,
# `stage_run_list/save` and `stage_store_machine`, and a scene/mode/run is still
# the same hash it always was: a scene is
# `{ name, kind, room, mode, modes, params, steps, version, updated }` and the
# JSON payloads are unchanged in shape.
#
# Scope follows the roadmap (§10.4): scene and mode definitions are house-wide, a
# run belongs to the machine that ran it (`machine = stage_store_machine()`).
# Every table carries `uuid`, `server_time` and `ost`, so `sync_table_list` finds
# it automatically - there is no separate sync list to edit.
#
# Two behaviours are deliberately kept from the settings cut:
#
#   * An empty scene/mode table reads as the seed (three scenes, the compiled
#     mode catalogue). A read never writes the seed; the first save writes the
#     whole seed list plus the new row. A delete materializes the surviving seed
#     with stable uuids before removing the named one, and every read honours the
#     durable `single` tombstone, so a deleted sample cannot reappear.
#   * A save may carry the whole record or only the fields it changes; omitted
#     `steps`/`modes`/`params` are kept, not silently cleared. `version` moves on
#     and `updated` is stamped.
#
# The old settings rows are still read, never deleted: an empty table is
# backfilled from them once, and a legacy row keeps contributing any *new* name
# the tables do not already hold (a peer that predates the tables can still add a
# mode). The table wins for every name it contains. The remaining cross-version
# caveat - an old peer editing a row the table already holds is ignored - is
# documented in docs/stage-tables.md.
#
# The resolver in JawnOS::Stage::Mode remains the authority on a mode's
# precedence and validation. `stage_mode_list`/`stage_mode_save` are the stored
# catalogue; the runner hands that list to the resolver as `definitions`, so a
# valid stored mode overrides its compiled names. An entry the resolver cannot
# read is ignored and reported in `definition_errors`, never applied in part.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);

# The tables this module owns. They are created lazily and idempotently so a
# script or a test that calls the store before the boot migration still works;
# the same statements live in database/schema.sql and Domain::Migrations.
my @SCHEMA = (
	'CREATE TABLE IF NOT EXISTS stage_scene (
		uuid VARCHAR(255) unique,
		name VARCHAR(255),
		kind VARCHAR(25),
		room VARCHAR(255),
		mode VARCHAR(25),
		payload LONGTEXT,
		position INTEGER,
		version INTEGER,
		updated VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_stage_scene ON stage_scene (name, room)',
	'CREATE TABLE IF NOT EXISTS stage_mode (
		uuid VARCHAR(255) unique,
		name VARCHAR(255),
		layer VARCHAR(25),
		priority INTEGER,
		"values" LONGTEXT,
		constraints LONGTEXT,
		version INTEGER,
		updated VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_stage_mode ON stage_mode (name)',
	'CREATE TABLE IF NOT EXISTS stage_run (
		uuid VARCHAR(255) unique,
		scene VARCHAR(255),
		room VARCHAR(255),
		mode VARCHAR(25),
		requested VARCHAR(255),
		started VARCHAR(25),
		finished VARCHAR(25),
		ok INTEGER,
		resolved LONGTEXT,
		steps LONGTEXT,
		result LONGTEXT,
		machine VARCHAR(255),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_stage_run ON stage_run (machine, started)',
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
	'CREATE TABLE IF NOT EXISTS stage_room (
		uuid VARCHAR(255) unique,
		name VARCHAR(255),
		payload LONGTEXT,
		position INTEGER,
		version INTEGER,
		updated VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_stage_room ON stage_room (name)',
	'CREATE TABLE IF NOT EXISTS stage_show (
		uuid VARCHAR(255) unique,
		name VARCHAR(255),
		payload LONGTEXT,
		position INTEGER,
		version INTEGER,
		updated VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_stage_show ON stage_show (name)',
);

my $SCHEMA_READY = 0;
my $DEFAULT_RUN_KEEP = 20;
my $MIN_RUN_KEEP = 1;
my $MAX_RUN_KEEP = 200;
my %SCENE_SAFETY = map { $_ => 1 } qw(guest home trusted);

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

# ---------------------------------------------------------------- small helpers

sub _now {
	my $now = eval { &subs::rightNow() };
	return defined $now && !ref $now ? $now : time() * 1000;
}

sub _uuid {
	my $uuid = eval { &subs::random_string_creator(15) };
	return defined $uuid && !ref $uuid && length $uuid ? $uuid : sprintf('%015d', int(rand(1e15)));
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

# The identity a run belongs to. Definitions are house-wide; a run is this
# machine's own record, so the row carries the signatorial. A house whose
# identity is not established yet still gets a usable local key.
sub stage_store_machine {
	my $sign = eval { &subs::signatorial_designer() };
	$sign = '' unless defined $sign && !ref $sign;
	$sign =~ s/^\s+|\s+$//g;
	return length $sign ? $sign : 'local';
}

# The legacy settings row for a collection. Never written; read for the one-time
# backfill and the additive overlay described above.
sub _legacy_list {
	my ($setting, $device) = @_;
	$device = 'all' unless defined $device && length $device;
	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $setting,
			device  => $device,
		});
	};
	return _decode_list((defined $raw && !ref $raw) ? "$raw" : '');
}

# A scene key is the stored name in the house's own spelling. A person and the
# Guide may name a scene either way ("Watch Movie" or "watch_movie").
sub _scene_key {
	my ($name) = @_;
	return '' if !defined $name || ref $name;
	my $key = eval { &subs::unformat_name($name) };
	return $key if defined $key && !ref $key;
	$name = "$name";
	$name = lc $name;
	$name =~ s/[\x00-\x1f\x7f]+//g;
	$name =~ s/\s+/_/g;
	$name =~ s/_+/_/g;
	$name =~ s/^_+|_+$//g;
	return $name;
}

sub _scene_match {
	my ($scene, $key, $room_key) = @_;
	return 0 unless ref $scene eq 'HASH';
	return 0 unless _scene_key($scene->{'name'} // '') eq $key;
	return 1 unless length $room_key;
	return _scene_key($scene->{'room'} // '') eq $room_key ? 1 : 0;
}

# ------------------------------------------------------------- tombstones
# A delete writes a durable `single` tombstone into sync_log before the row
# goes, so a peer that still holds the row cannot hand it back: the merge in
# Manager::Part17 drops any row whose uuid a `single` tombstone names. The
# entry also carries the stored name, which is what lets a read hide a seed or
# a legacy settings row that has no uuid of its own.
sub _stage_tombstones {
	my ($table) = @_;
	my %deleted = (uuid => {}, name => {});
	my $rows = eval {
		&subs::db_query(
			q{select uuid, additional from sync_log where tbl = ? and coalesce(scope, '') = 'single'},
			$table,
		)->hashes;
	} || [];
	for my $row ( @{ $rows } ) {
		next unless ref $row eq 'HASH';
		my $uuid = _text($row->{'uuid'});
		$deleted{'uuid'}{$uuid} = 1 if length $uuid;
		my $extra = eval { decode_json($row->{'additional'} // '') };
		next unless ref $extra eq 'HASH';
		my $name = _scene_key($extra->{'name'} // '');
		$deleted{'name'}{$name} = 1 if length $name;
	}
	return \%deleted;
}

sub _stage_tombstone {
	my ($table, $uuid, $name) = @_;
	return 0 unless defined $uuid && length $uuid;
	my $ok = eval {
		&subs::tombstone_writer({
			table      => $table,
			app        => 'stage',
			uuid       => $uuid,
			scope      => 'single',
			additional => { name => $name },
		});
		1;
	};
	return $ok ? 1 : 0;
}

# A seed scene is code, not a row. Every machine derives the same uuid for a
# seed name, so one house's tombstone matches the row a peer materialized from
# its own seed.
sub _seed_uuid {
	my ($name) = @_;
	my $key = _scene_key($name);
	return '' unless length $key;
	return 'stage_scene_seed_' . $key;
}

# The stable uuid for a row that is the pristine seed (no version yet). A scene
# the caller saved keeps its own uuid, so a deliberate re-add after a delete is
# a new row, never the tombstoned identity.
sub _seed_uuid_for_row {
	my ($row) = @_;
	return '' unless ref $row eq 'HASH';
	return '' if defined $row->{'version'};
	my $key = _scene_key($row->{'name'} // '');
	return '' unless length $key;
	my %seed = map { _scene_key($_->{'name'} // '') => 1 } @{ stage_scene_seed() };
	return $seed{$key} ? _seed_uuid($key) : '';
}

# ------------------------------------------------------------------- scenes

# Seeded scenes are data, not code: a room, a room mode and an ordered step list.
# watch_movie and party are no-op step lists for now (the mode resolves at the
# top of the run); the kitchen scene carries the one real step this slice can
# execute, a named play fed by the runtime `music_query`/`machine`.
sub stage_scene_seed {
	my @scenes = (
		{
			name  => 'watch_movie',
			kind  => 'home',
			room  => 'living room',
			mode  => 'movie',
			modes => [ qw(action dialogue night) ],
			params => [],
			steps => [],
		},
		{
			name  => 'music_in_the_kitchen',
			kind  => 'home',
			room  => 'kitchen',
			mode  => 'music',
			modes => [ qw(background dinner party) ],
			params => [ qw(music_query machine) ],
			steps => [
				{ type => 'music', query => '{music_query}', machine => '{machine}' },
			],
		},
		{
			name  => 'party',
			kind  => 'home',
			room  => 'living room',
			mode  => 'party',
			modes => [],
			params => [],
			steps => [],
		},
	);
	return \@scenes;
}

# The stored scene from a row: the JSON payload is authoritative for the parts
# with no column (modes/params/steps and any later field), the columns carry the
# indexed keys and the version. `uuid`/`position` are storage, not API.
sub _scene_from_row {
	my ($row) = @_;
	my $scene = _decode_hash($row->{'payload'});
	$scene->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
	$scene->{'kind'} = $row->{'kind'} if defined $row->{'kind'} && length $row->{'kind'};
	$scene->{'room'} = $row->{'room'} if defined $row->{'room'} && !ref $row->{'room'};
	$scene->{'mode'} = $row->{'mode'} if defined $row->{'mode'} && length $row->{'mode'};
	$scene->{'version'} = 0 + $row->{'version'} if defined $row->{'version'};
	$scene->{'updated'} = $row->{'updated'} if defined $row->{'updated'} && length $row->{'updated'};
	$scene->{'kind'} = 'home' unless defined $scene->{'kind'} && !ref $scene->{'kind'} && length $scene->{'kind'};
	$scene->{'room'} = '' unless defined $scene->{'room'} && !ref $scene->{'room'};
	$scene->{'mode'} = 'movie' unless defined $scene->{'mode'} && !ref $scene->{'mode'} && length $scene->{'mode'};
	my $safety = defined $scene->{'safety'} && !ref $scene->{'safety'} ? lc _text($scene->{'safety'}) : '';
	$scene->{'safety'} = $SCENE_SAFETY{$safety} ? $safety : 'home';
	return $scene;
}

# The column values for a scene. `position` is only set on an insert; an update
# keeps the stored order.
sub _scene_row {
	my ($scene, $position, $uuid) = @_;
	my %payload = %{ $scene };
	delete @payload{qw(name kind room mode version updated position server_time ost)};
	my %row = (
		name    => $scene->{'name'},
		kind    => (defined $scene->{'kind'} && !ref $scene->{'kind'} && length $scene->{'kind'}) ? $scene->{'kind'} : 'home',
		room    => (defined $scene->{'room'} && !ref $scene->{'room'}) ? $scene->{'room'} : '',
		mode    => (defined $scene->{'mode'} && !ref $scene->{'mode'} && length $scene->{'mode'}) ? $scene->{'mode'} : 'movie',
		payload => encode_json(\%payload),
	);
	$row{'position'} = $position if defined $position;
	$row{'uuid'} = $uuid if defined $uuid && length $uuid;
	$row{'version'} = 0 + $scene->{'version'} if defined $scene->{'version'} && !ref $scene->{'version'};
	$row{'updated'} = $scene->{'updated'} if defined $scene->{'updated'} && !ref $scene->{'updated'} && length $scene->{'updated'};
	return \%row;
}

sub _scene_count {
	my $row = eval { &subs::db_query('select count(*) as c from stage_scene')->hashes->[0] };
	return $row ? 0 + ($row->{'c'} || 0) : 0;
}

sub _scene_exists {
	my ($name) = @_;
	my $row = eval { &subs::db_query('select 1 from stage_scene where name = ? limit 1', $name)->hashes->[0] };
	return $row ? 1 : 0;
}

sub _scene_insert {
	my ($scene, $position, $uuid) = @_;
	my %copy = %{ $scene };
	my $row_uuid = (defined $uuid && length $uuid) ? $uuid : ($scene->{'uuid'} // _uuid());
	# An explicit uuid is storage, not part of the scene payload.
	delete $copy{'uuid'} if defined $uuid && length $uuid;
	my $row = _scene_row(\%copy, $position, $row_uuid);
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_insert('stage_scene', $row) ? 1 : 0 } ? 1 : 0;
}

sub _scene_update {
	my ($scene, $name) = @_;
	my $row = _scene_row($scene, undef, undef);
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_update('stage_scene', $row, { name => $name }) ? 1 : 0 } ? 1 : 0;
}

sub _scene_rows {
	my ($deleted) = @_;
	$deleted = _stage_tombstones('stage_scene') unless ref $deleted eq 'HASH';
	my $rows = eval { &subs::db_query('select * from stage_scene order by position, rowid')->hashes } || [];
	my @scenes;
	for my $row ( @{ $rows } ) {
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _text($row->{'uuid'}) };
		push @scenes, _scene_from_row($row);
	}
	return \@scenes;
}

# Copy the old settings collection into the empty table once. It does not write
# the seed; a save is what creates seed rows.
sub _backfill_scenes {
	return if _scene_count() > 0;
	my $legacy = _legacy_list('stage_scene', 'all');
	return unless @{ $legacy };
	my $deleted = _stage_tombstones('stage_scene');
	my $position = 0;
	for my $scene ( @{ $legacy } ) {
		next unless ref $scene eq 'HASH';
		my $key = _scene_key($scene->{'name'} // '');
		next if length $key && $deleted->{'name'}{$key};
		_scene_insert($scene, $position++);
	}
	return;
}

# The stored scenes, plus any legacy-only name, or the seed when nothing exists.
# The caller gets a fresh list, so it can edit its copy freely.
sub stage_scene_list {
	_ensure_schema();
	_backfill_scenes();

	my $deleted = _stage_tombstones('stage_scene');
	my $list = _scene_rows($deleted);
	my %have = map { _scene_key($_->{'name'} // '') => 1 } @{ $list };
	for my $legacy ( @{ _legacy_list('stage_scene', 'all') } ) {
		my $key = _scene_key($legacy->{'name'} // '');
		next unless length $key;
		next if $deleted->{'name'}{$key};
		next if $have{$key}++;
		push @{ $list }, $legacy;
	}
	return $list if @{ $list };

	# The seed is what an empty table reads as. A seed the house deleted must
	# stay deleted, so the fallback drops every name (or stable uuid) a
	# tombstone holds.
	my @seed = grep {
		my $key = _scene_key($_->{'name'} // '');
		length $key
			&& !$deleted->{'name'}{$key}
			&& !$deleted->{'uuid'}{ _seed_uuid($key) }
	} @{ stage_scene_seed() };
	return \@seed;
}

sub stage_scene_get {
	my ($name, $room) = @_;
	my $key = _scene_key($name);
	return undef unless length $key;
	my $room_key = defined $room && length $room ? _scene_key($room) : '';
	my $scenes = stage_scene_list();
	my ($scene) = grep { _scene_match($_, $key, $room_key) } @{ $scenes };
	return $scene if $scene;
	return stage_all_off_scene() if $key eq 'all_off' && !length $room_key;
	return undef;
}

# The built-in All off scene (job 00000203): one device step for every known
# device, asking for the capability it declares to be off. It is generated from
# the registry rather than stored so a newly registered device is included.
sub stage_all_off_scene {
	my $devices = eval { require JawnOS::Stage::Devices; JawnOS::Stage::Devices::stage_device_list() } || [];
	my @steps;
	for my $device ( @{ $devices } ) {
		next unless ref $device eq 'HASH';
		my $name = _text($device->{'name'});
		next unless length $name;
		my %declared = map { $_ => 1 }
			grep { !ref $_ } @{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };
		my $capability = $declared{'power'} ? 'power'
			: $declared{'state'} ? 'state'
			: $declared{'output'} ? 'output'
			: $declared{'screen'} ? 'screen'
			: 'power';
		my %step = ( type => 'device', device => $name, set => { $capability => 'off' } );
		my $room = _text($device->{'room'});
		$step{'room'} = $room if length $room;
		push @steps, \%step;
	}
	return {
		name      => 'all_off',
		kind      => 'home',
		room      => '',
		mode      => 'movie',
		modes     => [],
		params    => [],
		steps     => \@steps,
		safety    => 'home',
		version   => 0,
		generated => 1,
	};
}

# The home console read model: one card per stored room with the house player's
# now-playing track and the room's last scene result (job 00000203).
sub stage_room_home {
	my $rooms = stage_room_list();
	my $decks = eval { require JawnOS::Stage::Decks; JawnOS::Stage::Decks::stage_deck_read() };
	my $transport = ref $decks eq 'HASH' && ref $decks->{'audio'}{'transport'} eq 'HASH'
		? $decks->{'audio'}{'transport'} : {};
	my $now_playing = $transport->{'playing'} ? {
		state  => _text($transport->{'state'}),
		title  => _text($transport->{'title'}),
		artist => _text($transport->{'artist'}),
		album  => _text($transport->{'album'}),
		file   => _text($transport->{'file'}),
	} : undef;
	my $runs = eval { stage_run_list() } || [];
	my @cards;
	for my $room ( @{ $rooms } ) {
		next unless ref $room eq 'HASH';
		my $key = _scene_key($room->{'name'} // '');
		my ($last) = grep { ref $_ eq 'HASH' && _scene_key($_->{'room'} // '') eq $key } @{ $runs };
		my $last_run;
		if ($last) {
			my $mode = ref $last->{'mode'} eq 'HASH' ? _text($last->{'mode'}{'mode'}) : _text($last->{'mode'});
			$last_run = {
				scene    => _text($last->{'scene'}),
				ok       => $last->{'ok'} ? 1 : 0,
				mode     => $mode,
				finished => _text($last->{'finished'}),
			};
		}
		push @cards, {
			name          => _text($room->{'name'}),
			aliases       => ref $room->{'aliases'} eq 'ARRAY' ? [ @{ $room->{'aliases'} } ] : [],
			default_scene => _text($room->{'default_scene'}),
			audio_zone    => _text($room->{'audio_zone'}),
			now_playing   => $now_playing,
			last_run      => $last_run,
		};
	}
	return { ok => 1, count => scalar @cards, cards => \@cards };
}

# A seed has no row to delete. Materialize the surviving seed with its stable
# uuid first: the delete then has an identity to tombstone, and the other
# samples stay rows instead of an empty-table fallback that would recreate the
# deleted one on the next read.
sub _scene_materialize_seed {
	return 0 if _scene_count() > 0;
	my $deleted = _stage_tombstones('stage_scene');
	my $position = 0;
	my $wrote = 0;
	for my $seed ( @{ stage_scene_seed() } ) {
		my $key = _scene_key($seed->{'name'} // '');
		next if length $key && $deleted->{'name'}{$key};
		my $uuid = _seed_uuid($key);
		next if length $uuid && $deleted->{'uuid'}{$uuid};
		my %row = %{ $seed };
		$wrote++ if _scene_insert(\%row, $position++, $uuid);
	}
	return $wrote;
}

# Delete one stored scene by name (optionally narrowed by room) or by uuid.
# The tombstone is written before the row is removed: a delete that only
# touched the local table would be handed back by the next peer pull.
# A second delete is idempotent (`deleted => 0`), not an error.
sub stage_scene_delete {
	my ($spec) = @_;
	$spec = { name => $spec } unless ref $spec eq 'HASH';
	my $name = _scene_key($spec->{'name'} // '');
	my $uuid = _text($spec->{'uuid'});
	my $room = _scene_key($spec->{'room'} // '');
	return { ok => 0, error => 'a scene delete needs a name or a uuid' }
		unless length $name || length $uuid;

	_ensure_schema();
	_backfill_scenes();
	# A seed is not a row until this moment; give it one so it can be deleted.
	_scene_materialize_seed();

	my $deleted = _stage_tombstones('stage_scene');
	my $rows = eval { &subs::db_query('select uuid, name, room from stage_scene order by position, rowid')->hashes } || [];
	my $row;
	for my $candidate ( @{ $rows } ) {
		next unless ref $candidate eq 'HASH';
		if (length $uuid) {
			next unless _text($candidate->{'uuid'}) eq $uuid;
		}
		else {
			next unless _scene_key($candidate->{'name'} // '') eq $name;
			next if length $room && _scene_key($candidate->{'room'} // '') ne $room;
		}
		$row = $candidate;
		last;
	}

	unless ($row) {
		# A tombstone that already names this record is a completed delete, not
		# a miss: the second call answers `deleted => 0`.
		my $held = (length $uuid && $deleted->{'uuid'}{$uuid})
			|| (length $name && $deleted->{'name'}{$name});
		return {
			ok => 1, deleted => 0, already => 1, table => 'stage_scene',
			name => $name, uuid => $uuid, count => _scene_count(),
		} if $held;
		return { ok => 0, error => length $uuid
			? 'no stored scene has that uuid'
			: "no scene named '$name'" };
	}

	my $target_uuid = _text($row->{'uuid'});
	my $target_name = _scene_key($row->{'name'} // '');
	return { ok => 0, error => 'the scene has no uuid to tombstone' }
		unless length $target_uuid;
	return { ok => 0, error => 'the delete could not be recorded for sync' }
		unless _stage_tombstone('stage_scene', $target_uuid, $target_name);
	my $removed = eval { &subs::db_delete('stage_scene', { uuid => $target_uuid }) };
	return { ok => 0, error => 'the scene could not be deleted' } unless $removed;
	return {
		ok => 1, deleted => 1, table => 'stage_scene',
		uuid => $target_uuid, name => $target_name, count => _scene_count(),
	};
}

# Save one scene, keyed by its name. The first save starts from the seed when the
# table is empty, so the three sample scenes stay rows (and can be deleted like
# any other row afterwards). A save replaces the same name in place and
# increments `version`.
sub stage_scene_save {
	my ($scene) = @_;
	return { ok => 0, error => 'a scene must be an object' } unless ref $scene eq 'HASH';

	my $name = _scene_key($scene->{'name'} // '');
	return { ok => 0, error => 'a scene needs a name' } unless length $name;

	my %scene_in = %{ $scene };
	if (exists $scene_in{'safety'}) {
		my $raw = $scene_in{'safety'};
		my $safety = (defined $raw && !ref $raw) ? lc _text($raw) : '';
		return { ok => 0, error => 'the scene safety must be guest, home or trusted' }
			unless $SCENE_SAFETY{$safety};
		$scene_in{'safety'} = $safety;
	}

	_ensure_schema();
	_backfill_scenes();

	my $list = stage_scene_list();
	my $saved;
	for my $row ( @{ $list } ) {
		next unless _scene_key($row->{'name'} // '') eq $name;
		# Optimistic concurrency: a caller that names the version it last read
		# is refused when the stored row has moved on. A caller that omits it
		# keeps the old last-writer-wins behaviour.
		if (defined $scene->{'version'} && !ref $scene->{'version'}
			&& defined $row->{'version'} && !ref $row->{'version'}
			&& 0 + $scene->{'version'} != 0 + $row->{'version'}) {
			return {
				ok      => 0,
				stale   => 1,
				error   => "scene '$name' is at version " . (0 + $row->{'version'}),
				version => 0 + $row->{'version'},
				scene   => $row,
			};
		}
		# A save may carry the whole scene or only the fields it changes.
		# Start from the stored row so an omitted `steps`/`modes`/`params`
		# is kept rather than silently cleared.
		my %merged = (%{ $row }, %scene_in);
		$merged{'name'} = $name;
		$merged{'kind'} = 'home' unless defined $merged{'kind'} && length $merged{'kind'};
		$merged{'room'} = '' unless defined $merged{'room'} && !ref $merged{'room'};
		$merged{'mode'} = 'movie' unless defined $merged{'mode'} && length $merged{'mode'};
		my $merged_safety = lc _text($merged{'safety'});
		$merged{'safety'} = $SCENE_SAFETY{$merged_safety} ? $merged_safety : 'home';
		$merged{'modes'} = [] unless ref $merged{'modes'} eq 'ARRAY';
		$merged{'params'} = [] unless ref $merged{'params'} eq 'ARRAY';
		$merged{'steps'} = [] unless ref $merged{'steps'} eq 'ARRAY';
		$merged{'version'} = 0 + ($row->{'version'} // 0) + 1;
		$merged{'updated'} = _now();
		%{ $row } = %merged;
		$saved = $row;
		last;
	}
	unless ($saved) {
		my %fresh = %scene_in;
		$fresh{'name'} = $name;
		$fresh{'kind'} = 'home' unless defined $fresh{'kind'} && length $fresh{'kind'};
		$fresh{'room'} = '' unless defined $fresh{'room'} && !ref $fresh{'room'};
		$fresh{'mode'} = 'movie' unless defined $fresh{'mode'} && length $fresh{'mode'};
		my $fresh_safety = lc _text($fresh{'safety'});
		$fresh{'safety'} = $SCENE_SAFETY{$fresh_safety} ? $fresh_safety : 'home';
		$fresh{'modes'} = [] unless ref $fresh{'modes'} eq 'ARRAY';
		$fresh{'params'} = [] unless ref $fresh{'params'} eq 'ARRAY';
		$fresh{'steps'} = [] unless ref $fresh{'steps'} eq 'ARRAY';
		$fresh{'version'} = 1;
		$fresh{'updated'} = _now();
		push @{ $list }, \%fresh;
		$saved = $list->[-1];
	}

	my $ok;
	if (_scene_count() == 0) {
		# First save: the seed (or the legacy rows) plus the new scene. A pristine
		# seed row gets its stable uuid, so a later delete matches on every peer.
		my $position = 0;
		$ok = 1;
		for my $row ( @{ $list } ) {
			my $uuid = _seed_uuid_for_row($row);
			$ok = 0 unless _scene_insert($row, $position++, $uuid);
		}
	}
	elsif (_scene_exists($name)) {
		$ok = _scene_update($saved, $name);
	}
	else {
		$ok = _scene_insert($saved, _scene_count());
	}

	return { ok => 0, error => 'the scene could not be saved' } unless $ok;
	return { ok => 1, scene => $saved, count => scalar @{ $list } };
}

# -------------------------------------------------------------------- modes

# The compiled table is the first catalogue, the same way the seed is the first
# scene list. A stored mode overrides its compiled names for the page and the
# future console; the resolver still owns the effective values.
sub stage_mode_list {
	_ensure_schema();
	_backfill_modes();

	my $deleted = _stage_tombstones('stage_mode');
	my $list = _mode_rows($deleted);
	my %have = map { _scene_key($_->{'name'} // '') => 1 } @{ $list };
	for my $legacy ( @{ _legacy_list('stage_mode', 'all') } ) {
		my $key = _scene_key($legacy->{'name'} // '');
		next unless length $key;
		next if $deleted->{'name'}{$key};
		next if $have{$key}++;
		push @{ $list }, $legacy;
	}
	return $list if @{ $list };

	require JawnOS::Stage::Mode;
	my %definitions = JawnOS::Stage::Mode::stage_mode_definitions();
	return [
		map {
			my %row = %{ $definitions{$_} };
			{ name => $_, %row };
		} grep { !$deleted->{'name'}{ _scene_key($_) } } sort keys %definitions
	];
}

sub stage_mode_get {
	my ($name) = @_;
	my $key = _scene_key($name);
	return undef unless length $key;
	my ($mode) = grep { _scene_key($_->{'name'} // '') eq $key } @{ stage_mode_list() };
	return $mode;
}

sub _mode_is_compiled {
	my ($name) = @_;
	my $key = _scene_key($name);
	return 0 unless length $key;
	require JawnOS::Stage::Mode;
	my %definitions = JawnOS::Stage::Mode::stage_mode_definitions();
	return exists $definitions{$key} ? 1 : 0;
}

# Delete one stored mode by name or uuid. A compiled mode that has no stored row
# is refused: the catalogue is code, and removing the code's name here would only
# make it read back from the compiled fallback. Save an override to change it, or
# delete the stored override to drop it from the catalogue while any stored row
# remains. Like a scene, the tombstone is written before the row goes, and a
# second delete answers `deleted => 0`.
sub stage_mode_delete {
	my ($spec) = @_;
	$spec = { name => $spec } unless ref $spec eq 'HASH';
	my $name = _scene_key($spec->{'name'} // '');
	my $uuid = _text($spec->{'uuid'});
	return { ok => 0, error => 'a mode delete needs a name or a uuid' }
		unless length $name || length $uuid;

	_ensure_schema();
	_backfill_modes();

	my $deleted = _stage_tombstones('stage_mode');
	my $rows = eval { &subs::db_query('select uuid, name from stage_mode order by priority, rowid')->hashes } || [];
	my $row;
	for my $candidate ( @{ $rows } ) {
		next unless ref $candidate eq 'HASH';
		if (length $uuid) {
			next unless _text($candidate->{'uuid'}) eq $uuid;
		}
		else {
			next unless _scene_key($candidate->{'name'} // '') eq $name;
		}
		$row = $candidate;
		last;
	}

	unless ($row) {
		my $held = (length $uuid && $deleted->{'uuid'}{$uuid})
			|| (length $name && $deleted->{'name'}{$name});
		return {
			ok => 1, deleted => 0, already => 1, table => 'stage_mode',
			name => $name, uuid => $uuid, count => _mode_count(),
		} if $held;
		if (!length $uuid && _mode_is_compiled($name)) {
			return {
				ok => 0, compiled => 1, table => 'stage_mode', name => $name,
				error => "the compiled mode '$name' cannot be deleted; save an override first",
			};
		}
		return { ok => 0, error => length $uuid
			? 'no stored mode has that uuid'
			: "no mode named '$name'" };
	}

	my $target_uuid = _text($row->{'uuid'});
	my $target_name = _scene_key($row->{'name'} // '');
	return { ok => 0, error => 'the mode has no uuid to tombstone' }
		unless length $target_uuid;
	return { ok => 0, error => 'the delete could not be recorded for sync' }
		unless _stage_tombstone('stage_mode', $target_uuid, $target_name);
	my $removed = eval { &subs::db_delete('stage_mode', { uuid => $target_uuid }) };
	return { ok => 0, error => 'the mode could not be deleted' } unless $removed;
	return {
		ok => 1, deleted => 1, table => 'stage_mode',
		uuid => $target_uuid, name => $target_name, count => _mode_count(),
	};
}

# A mode row keeps its compiled/edited definition in `values` as one flat JSON
# object, so the read rebuilds exactly the keys the caller saved. `layer` is the
# indexed key; `priority` is storage order and is never exposed (the resolver
# rejects an unknown definition key). `constraints` is reserved for a later split
# of the constraint vocabulary and is only restored when the caller set it.
sub _mode_from_row {
	my ($row) = @_;
	my $mode = _decode_hash($row->{'values'});
	my $constraints = _decode_hash($row->{'constraints'});
	$mode->{'constraints'} = $constraints if %{ $constraints };
	$mode->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
	$mode->{'layer'} = $row->{'layer'} if defined $row->{'layer'} && length $row->{'layer'};
	$mode->{'version'} = 0 + $row->{'version'} if defined $row->{'version'};
	$mode->{'updated'} = $row->{'updated'} if defined $row->{'updated'} && length $row->{'updated'};
	$mode->{'layer'} = 'room' unless defined $mode->{'layer'} && !ref $mode->{'layer'} && length $mode->{'layer'};
	return $mode;
}

sub _mode_row {
	my ($mode, $position, $uuid) = @_;
	my %values = %{ $mode };
	my $constraints = ref $values{'constraints'} eq 'HASH' ? delete $values{'constraints'} : undef;
	delete @values{qw(name layer version updated server_time ost uuid)};
	my %row = (
		name   => $mode->{'name'},
		layer  => (defined $mode->{'layer'} && !ref $mode->{'layer'} && length $mode->{'layer'}) ? $mode->{'layer'} : 'room',
		values => encode_json(\%values),
	);
	$row{'priority'} = $position if defined $position;
	$row{'constraints'} = encode_json($constraints) if $constraints;
	$row{'uuid'} = $uuid if defined $uuid && length $uuid;
	$row{'version'} = 0 + $mode->{'version'} if defined $mode->{'version'} && !ref $mode->{'version'};
	$row{'updated'} = $mode->{'updated'} if defined $mode->{'updated'} && !ref $mode->{'updated'} && length $mode->{'updated'};
	return \%row;
}

sub _mode_count {
	my $row = eval { &subs::db_query('select count(*) as c from stage_mode')->hashes->[0] };
	return $row ? 0 + ($row->{'c'} || 0) : 0;
}

sub _mode_exists {
	my ($name) = @_;
	my $row = eval { &subs::db_query('select 1 from stage_mode where name = ? limit 1', $name)->hashes->[0] };
	return $row ? 1 : 0;
}

sub _mode_insert {
	my ($mode, $position) = @_;
	my $row = _mode_row($mode, $position, ($mode->{'uuid'} // _uuid()));
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_insert('stage_mode', $row) ? 1 : 0 } ? 1 : 0;
}

sub _mode_update {
	my ($mode, $name) = @_;
	my $row = _mode_row($mode, undef, undef);
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_update('stage_mode', $row, { name => $name }) ? 1 : 0 } ? 1 : 0;
}

sub _mode_rows {
	my ($deleted) = @_;
	$deleted = _stage_tombstones('stage_mode') unless ref $deleted eq 'HASH';
	my $rows = eval { &subs::db_query('select * from stage_mode order by priority, rowid')->hashes } || [];
	my @modes;
	for my $row ( @{ $rows } ) {
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _text($row->{'uuid'}) };
		push @modes, _mode_from_row($row);
	}
	return \@modes;
}

sub _backfill_modes {
	return if _mode_count() > 0;
	my $legacy = _legacy_list('stage_mode', 'all');
	return unless @{ $legacy };
	my $deleted = _stage_tombstones('stage_mode');
	my $position = 0;
	for my $mode ( @{ $legacy } ) {
		next unless ref $mode eq 'HASH';
		my $key = _scene_key($mode->{'name'} // '');
		next if length $key && $deleted->{'name'}{$key};
		_mode_insert($mode, $position++);
	}
	return;
}

sub stage_mode_save {
	my ($mode) = @_;
	return { ok => 0, error => 'a mode must be an object' } unless ref $mode eq 'HASH';

	my $name = _scene_key($mode->{'name'} // '');
	return { ok => 0, error => 'a mode needs a name' } unless length $name;

	_ensure_schema();
	_backfill_modes();

	my $list = stage_mode_list();
	my $saved;
	for my $row ( @{ $list } ) {
		next unless _scene_key($row->{'name'} // '') eq $name;
		# The same optimistic check the scene save uses: a named version must
		# match the stored row, or the save is refused without writing. No
		# version keeps last-writer-wins.
		if (defined $mode->{'version'} && !ref $mode->{'version'}
			&& defined $row->{'version'} && !ref $row->{'version'}
			&& 0 + $mode->{'version'} != 0 + $row->{'version'}) {
			return {
				ok      => 0,
				stale   => 1,
				error   => "mode '$name' is at version " . (0 + $row->{'version'}),
				version => 0 + $row->{'version'},
				mode    => $row,
			};
		}
		my %merged = (%{ $row }, %{ $mode });
		$merged{'name'} = $name;
		$merged{'version'} = 0 + ($row->{'version'} // 0) + 1;
		$merged{'updated'} = _now();
		%{ $row } = %merged;
		$saved = $row;
		last;
	}
	unless ($saved) {
		my %fresh = %{ $mode };
		$fresh{'name'} = $name;
		$fresh{'layer'} = 'room' unless defined $fresh{'layer'} && length $fresh{'layer'};
		$fresh{'version'} = 1;
		$fresh{'updated'} = _now();
		push @{ $list }, \%fresh;
		$saved = $list->[-1];
	}

	my $ok;
	if (_mode_count() == 0) {
		my $position = 0;
		$ok = 1;
		for my $row ( @{ $list } ) {
			$ok = 0 unless _mode_insert($row, $position++);
		}
	}
	elsif (_mode_exists($name)) {
		$ok = _mode_update($saved, $name);
	}
	else {
		$ok = _mode_insert($saved, _mode_count());
	}

	return { ok => 0, error => 'the mode could not be saved' } unless $ok;
	return { ok => 1, mode => (stage_mode_get($name) // {}), count => scalar @{ $list } };
}

# --------------------------------------------------------------------- runs

# A run hash has many shapes (the runner adds `mode`, `resolved`, `steps`,
# `facts`, `music`). The whole hash is kept in `result` so the read gives back
# exactly what was saved; the scalar columns are the indexed keys and the pieces
# a later view may query. `uuid`/`server_time`/`ost` are storage only.
sub _run_mode_name {
	my ($mode) = @_;
	return _text($mode) if defined $mode && !ref $mode;
	return _text($mode->{'mode'}) if ref $mode eq 'HASH';
	return '';
}

sub _run_from_row {
	my ($row) = @_;
	my $run = _decode_hash($row->{'result'});
	$run->{'scene'} = $row->{'scene'} if !defined $run->{'scene'} && defined $row->{'scene'};
	$run->{'room'} = $row->{'room'} if !defined $run->{'room'} && defined $row->{'room'};
	$run->{'requested'} = $row->{'requested'} if !defined $run->{'requested'} && defined $row->{'requested'} && length $row->{'requested'};
	$run->{'started'} = $row->{'started'} if !defined $run->{'started'} && defined $row->{'started'};
	$run->{'finished'} = $row->{'finished'} if !defined $run->{'finished'} && defined $row->{'finished'};
	$run->{'ok'} = 0 + $row->{'ok'} if !defined $run->{'ok'} && defined $row->{'ok'};
	$run->{'machine'} = $row->{'machine'} if !defined $run->{'machine'} && defined $row->{'machine'} && length $row->{'machine'};
	$run->{'uuid'} = $row->{'uuid'} if !defined $run->{'uuid'} && defined $row->{'uuid'} && length $row->{'uuid'};
	$run->{'resolved'} = _decode_hash($row->{'resolved'}) if !ref $run->{'resolved'} && defined $row->{'resolved'};
	$run->{'steps'} = _decode_list($row->{'steps'}) if !ref $run->{'steps'} && defined $row->{'steps'};
	return $run;
}

sub _run_row {
	my ($run, $machine) = @_;
	my %result = %{ $run };
	delete @result{qw(uuid server_time ost)};
	my %row = (
		scene    => _text($run->{'scene'}),
		room     => _text($run->{'room'}),
		mode     => _run_mode_name($run->{'mode'}),
		requested => _text($run->{'requested'}),
		started  => (defined $run->{'started'} && !ref $run->{'started'}) ? "$run->{'started'}" : '',
		finished => (defined $run->{'finished'} && !ref $run->{'finished'}) ? "$run->{'finished'}" : '',
		ok       => $run->{'ok'} ? 1 : 0,
		result   => encode_json(\%result),
		machine  => $machine,
	);
	$row{'resolved'} = encode_json($run->{'resolved'}) if ref $run->{'resolved'} eq 'HASH';
	$row{'steps'} = encode_json($run->{'steps'}) if ref $run->{'steps'} eq 'ARRAY';
	$row{'uuid'} = $run->{'uuid'} if defined $run->{'uuid'} && !ref $run->{'uuid'} && length $run->{'uuid'};
	return \%row;
}

sub _run_insert {
	my ($run, $machine) = @_;
	my $row = _run_row($run, $machine);
	$row->{'uuid'} = _uuid() unless $row->{'uuid'};
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_insert('stage_run', $row) ? 1 : 0 } ? 1 : 0;
}

# A run collection is this machine's own, so the empty-table backfill is per
# machine: a house with runs for another host still imports its own old row.
sub _backfill_runs {
	my ($machine) = @_;
	my $row = eval { &subs::db_query('select 1 from stage_run where machine = ? limit 1', $machine)->hashes->[0] };
	return if $row;
	# A deleted run stays gone: do not re-import the old settings list just
	# because the last local row was removed.
	my $deleted = _stage_tombstones('stage_run');
	return if keys %{ $deleted->{'uuid'} };
	my $legacy = _legacy_list('stage_run', $machine);
	return unless @{ $legacy };
	# The old list was newest first; insert it oldest first so a rowid tiebreak
	# keeps the same order for rows with no `started`.
	for my $run ( reverse @{ $legacy } ) {
		next unless ref $run eq 'HASH';
		_run_insert($run, $machine);
	}
	return;
}

# How many runs this machine keeps (1-200, default 20). A bounded setting so a
# typo cannot erase the history or leave it unbounded.
sub stage_run_keep {
	my $raw = eval { &subs::setting_grabber({ app => 'stage', setting => 'run_keep' }) };
	return $DEFAULT_RUN_KEEP unless defined $raw && !ref $raw && $raw =~ /^\d+$/;
	my $value = 0 + $raw;
	return $DEFAULT_RUN_KEEP if $value < $MIN_RUN_KEEP || $value > $MAX_RUN_KEEP;
	return $value;
}

sub stage_run_keep_set {
	my ($value) = @_;
	$value = '' if ref $value;
	unless (defined $value && $value =~ /^\d+$/) {
		return { ok => 0, error => "run retention must be a whole number from $MIN_RUN_KEEP to $MAX_RUN_KEEP" };
	}
	my $keep = 0 + $value;
	if ($keep < $MIN_RUN_KEEP || $keep > $MAX_RUN_KEEP) {
		return { ok => 0, error => "run retention must be a whole number from $MIN_RUN_KEEP to $MAX_RUN_KEEP" };
	}
	my $saved = eval {
		&subs::setting_setter({ app => 'stage', setting => 'run_keep', value => "$keep" });
		1;
	};
	return { ok => 0, error => 'the run retention setting could not be saved' } unless $saved;
	return { ok => 1, value => $keep };
}

# Newest first. A run is this machine's record, so the rows are filtered by the
# signatorial. The cast keeps numeric epoch-ms text in numeric order.
sub stage_run_list {
	_ensure_schema();
	my $machine = stage_store_machine();
	_backfill_runs($machine);
	my $rows = eval {
		&subs::db_query(
			'select * from stage_run where machine = ? '
			. 'order by coalesce(cast(started as integer), 0) desc, rowid desc',
			$machine,
		)->hashes;
	} || [];
	return [ map { _run_from_row($_) } @{ $rows } ];
}

# The cross-machine run view: every synced stage_run row, newest first, with the
# machine named on each run and a per-machine count. Definitions stay house-wide;
# runs are still written and retained per signatorial (stage_run_save trims only
# this machine's history). A machine filter narrows the view without changing
# whose rows they are; `machine => 'all'` (or none) lists every machine.
sub stage_run_view {
	my ($spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	_ensure_schema();
	my $local = stage_store_machine();
	_backfill_runs($local);

	my $machine = _text($spec->{'machine'});
	my $limit = $spec->{'limit'};
	$limit = 50 unless defined $limit && !ref $limit && $limit =~ /^\d+$/ && $limit >= 1;
	$limit = 200 if $limit > 200;

	my $deleted = _stage_tombstones('stage_run');
	my $rows = eval {
		&subs::db_query(
			'select * from stage_run '
			. 'order by coalesce(cast(started as integer), 0) desc, rowid desc',
		)->hashes;
	} || [];

	my (%counts, @runs);
	for my $row ( @{ $rows } ) {
		next unless ref $row eq 'HASH';
		my $uuid = _text($row->{'uuid'});
		next if length $uuid && $deleted->{'uuid'}{$uuid};
		my $which = _text($row->{'machine'});
		$which = $local unless length $which;
		my $run = _run_from_row($row);
		$run->{'machine'} = $which;
		$counts{$which}++;
		next if length $machine && lc $machine ne 'all' && $which ne $machine;
		push @runs, $run;
	}

	my $total = scalar @runs;
	@runs = @runs[0 .. ($total < $limit ? $total - 1 : $limit - 1)] if $total > $limit;
	my @machines = sort {
		($a eq $local ? 0 : 1) <=> ($b eq $local ? 0 : 1) || $a cmp $b
	} keys %{ \%counts };
	return {
		ok       => 1,
		local    => $local,
		machine  => (length $machine ? $machine : 'all'),
		machines => \@machines,
		counts   => \%counts,
		runs     => \@runs,
		total    => $total,
		shown    => scalar @runs,
		limit    => $limit,
	};
}

sub stage_run_save {
	my ($run) = @_;
	return { ok => 0, error => 'a run must be an object' } unless ref $run eq 'HASH';

	_ensure_schema();
	my $machine = stage_store_machine();
	my %saved = %{ $run };
	$saved{'machine'} = $machine unless defined $saved{'machine'} && length $saved{'machine'};
	$saved{'uuid'} = _uuid() unless defined $saved{'uuid'} && length $saved{'uuid'};

	return { ok => 0, error => 'the run could not be saved' }
		unless _run_insert(\%saved, $machine);
	$run->{'uuid'} = $saved{'uuid'};

	# Keep the newest stage_run_keep() runs for this machine and drop the rest.
	# The same order the read uses decides which is oldest.
	my $keep = stage_run_keep();
	my $rows = eval {
		&subs::db_query(
			'select uuid from stage_run where machine = ? '
			. 'order by coalesce(cast(started as integer), 0) desc, rowid desc',
			$machine,
		)->hashes;
	} || [];
	my $count = scalar @{ $rows };
	if ($count > $keep) {
		for my $old ( @{ $rows }[$keep .. $#{ $rows }] ) {
			next unless ref $old eq 'HASH' && defined $old->{'uuid'};
			eval { &subs::db_delete('stage_run', { uuid => $old->{'uuid'} }) };
		}
		$count = $keep;
	}

	return { ok => 1, run => \%saved, count => $count };
}

# Delete one of this machine's runs with a durable tombstone, like a scene or a
# device. A second delete answers deleted => 0.
sub stage_run_delete {
	my ($spec) = @_;
	$spec = { uuid => $spec } unless ref $spec eq 'HASH';
	my $uuid = _text($spec->{'uuid'});
	return { ok => 0, error => 'a run delete needs a uuid' } unless length $uuid;

	_ensure_schema();
	my $machine = stage_store_machine();
	my $deleted = _stage_tombstones('stage_run');
	my $row = eval {
		&subs::db_query(
			'select uuid, scene, room from stage_run where uuid = ? and machine = ? limit 1',
			$uuid, $machine,
		)->hash;
	};
	unless ($row) {
		return {
			ok => 1, deleted => 0, already => 1, table => 'stage_run',
			uuid => $uuid, count => _run_count($machine),
		} if $deleted->{'uuid'}{$uuid};
		my $other = eval { &subs::db_query('select 1 from stage_run where uuid = ? limit 1', $uuid)->hash };
		return { ok => 0, error => 'that run belongs to another machine' } if $other;
		return { ok => 0, error => 'no stored run has that uuid' };
	}

	return { ok => 0, error => 'the delete could not be recorded for sync' }
		unless _stage_tombstone('stage_run', $uuid, _text($row->{'scene'}));
	my $removed = eval { &subs::db_delete('stage_run', { uuid => $uuid }) };
	return { ok => 0, error => 'the run could not be deleted' } unless $removed;
	return {
		ok => 1, deleted => 1, table => 'stage_run', uuid => $uuid,
		count => _run_count($machine),
	};
}

sub _run_count {
	my ($machine) = @_;
	my $row = eval { &subs::db_query('select count(*) as c from stage_run where machine = ?', $machine)->hash } || {};
	return 0 + ($row->{'c'} // 0);
}

# ---------------------------------------------------------------- rooms
# A room is a named place the house's scenes and devices belong to. It is a
# definition like a scene or mode: kept for the whole house, keyed by its name,
# with aliases a person may say ("lounge" -> living_room). `stage_room_match`
# is the shared matcher the scene alias index and the device lookup both use,
# so the same words reach the same place.

sub _room_from_row {
	my ($row) = @_;
	my $room = _decode_hash($row->{'payload'});
	$room->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
	$room->{'version'} = 0 + $row->{'version'} if defined $row->{'version'} && !ref $row->{'version'};
	$room->{'updated'} = $row->{'updated'} if defined $row->{'updated'} && length $row->{'updated'};
	$room->{'aliases'} = [] unless ref $room->{'aliases'} eq 'ARRAY';
	return $room;
}

sub _room_row {
	my ($room, $position) = @_;
	my %payload = %{ $room };
	delete @payload{qw(name version updated position uuid server_time ost)};
	my %row = (
		name    => $room->{'name'},
		payload => encode_json(\%payload),
	);
	$row{'position'} = $position if defined $position;
	$row{'version'} = 0 + $room->{'version'} if defined $room->{'version'} && !ref $room->{'version'};
	$row{'updated'} = $room->{'updated'} if defined $room->{'updated'} && !ref $room->{'updated'} && length $room->{'updated'};
	return \%row;
}

sub _room_count {
	my $row = eval { &subs::db_query('select count(*) as c from stage_room')->hashes->[0] };
	return $row ? 0 + ($row->{'c'} || 0) : 0;
}

sub _room_insert {
	my ($room, $position) = @_;
	my $row = _room_row($room, $position);
	$row->{'uuid'} = _uuid();
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_insert('stage_room', $row) ? 1 : 0 } ? 1 : 0;
}

sub _room_update {
	my ($room, $name) = @_;
	my $row = _room_row($room, undef);
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_update('stage_room', $row, { name => $name }) ? 1 : 0 } ? 1 : 0;
}

sub stage_room_list {
	_ensure_schema();
	my $deleted = _stage_tombstones('stage_room');
	my $rows = eval { &subs::db_query('select * from stage_room order by position, rowid')->hashes } || [];
	my @rooms;
	for my $row ( @{ $rows } ) {
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _text($row->{'uuid'}) };
		push @rooms, _room_from_row($row);
	}
	return \@rooms;
}

# Find a room by its stored name or by one of its aliases.
sub stage_room_get {
	my ($name) = @_;
	my $key = _scene_key($name);
	return undef unless length $key;
	my $rooms = stage_room_list();
	for my $room ( @{ $rooms } ) {
		return $room if _scene_key($room->{'name'} // '') eq $key;
	}
	for my $room ( @{ $rooms } ) {
		my $aliases = ref $room->{'aliases'} eq 'ARRAY' ? $room->{'aliases'} : [];
		for my $alias ( @{ $aliases } ) {
			next if ref $alias;
			return $room if _scene_key($alias) eq $key;
		}
	}
	return undef;
}

sub stage_room_save {
	my ($room) = @_;
	return { ok => 0, error => 'a room must be an object' } unless ref $room eq 'HASH';
	my $name = _scene_key($room->{'name'} // '');
	return { ok => 0, error => 'a room needs a name' } unless length $name;

	_ensure_schema();
	my $deleted = _stage_tombstones('stage_room');
	my $rows = eval { &subs::db_query('select * from stage_room order by position, rowid')->hashes } || [];
	my ($stored_row) = grep {
		ref $_ eq 'HASH'
			&& _scene_key($_->{'name'} // '') eq $name
			&& !(defined $_->{'uuid'} && $deleted->{'uuid'}{ _text($_->{'uuid'}) })
	} @{ $rows };
	my $row = $stored_row ? _room_from_row($stored_row) : undef;

	if ($row && defined $room->{'version'} && !ref $room->{'version'}
		&& defined $row->{'version'} && !ref $row->{'version'}
		&& 0 + $room->{'version'} != 0 + $row->{'version'}) {
		return {
			ok      => 0,
			stale   => 1,
			error   => "room '$name' is at version " . (0 + $row->{'version'}),
			version => 0 + $row->{'version'},
			room    => $row,
		};
	}

	my %merged = $row ? (%{ $row }, %{ $room }) : %{ $room };
	$merged{'name'} = $name;

	if (exists $room->{'aliases'}) {
		return { ok => 0, error => 'aliases must be a list' }
			unless ref $room->{'aliases'} eq 'ARRAY';
		my (@aliases, %seen);
		for my $raw ( @{ $room->{'aliases'} } ) {
			next if ref $raw;
			my $alias = _scene_key($raw);
			next unless length $alias;
			next if $alias eq $name;
			next if $seen{$alias}++;
			push @aliases, $alias;
		}
		$merged{'aliases'} = \@aliases;
	}
	elsif (!$row) {
		$merged{'aliases'} = [];
	}

	for my $field (qw(default_scene audio_zone)) {
		next unless exists $room->{$field};
		return { ok => 0, error => "the $field must be a name" } if ref $room->{$field};
		my $value = _scene_key($room->{$field});
		if (length $value) { $merged{$field} = $value }
		else               { delete $merged{$field} }
	}

	$merged{'version'} = $row ? 0 + ($row->{'version'} // 0) + 1 : 1;
	$merged{'updated'} = _now();

	my $ok = $stored_row
		? _room_update(\%merged, $name)
		: _room_insert(\%merged, _room_count());
	return { ok => 0, error => 'the room could not be saved' } unless $ok;
	return { ok => 1, room => \%merged, count => _room_count() };
}

sub stage_room_delete {
	my ($spec) = @_;
	$spec = { name => $spec } unless ref $spec eq 'HASH';
	my $name = _scene_key($spec->{'name'} // '');
	my $uuid = _text($spec->{'uuid'});
	return { ok => 0, error => 'a room delete needs a name or a uuid' }
		unless length $name || length $uuid;

	_ensure_schema();
	my $deleted = _stage_tombstones('stage_room');
	my $rows = eval { &subs::db_query('select uuid, name from stage_room order by position, rowid')->hashes } || [];
	my $row;
	for my $candidate ( @{ $rows } ) {
		next unless ref $candidate eq 'HASH';
		if (length $uuid) {
			next unless _text($candidate->{'uuid'}) eq $uuid;
		}
		else {
			next unless _scene_key($candidate->{'name'} // '') eq $name;
		}
		$row = $candidate;
		last;
	}

	unless ($row) {
		my $held = (length $uuid && $deleted->{'uuid'}{$uuid})
			|| (length $name && $deleted->{'name'}{$name});
		return {
			ok => 1, deleted => 0, already => 1, table => 'stage_room',
			name => $name, uuid => $uuid, count => _room_count(),
		} if $held;
		return { ok => 0, error => length $uuid
			? 'no stored room has that uuid'
			: "no room named '$name'" };
	}

	my $target_uuid = _text($row->{'uuid'});
	my $target_name = _scene_key($row->{'name'} // '');
	if (!length $target_uuid) {
		$target_uuid = _uuid();
		my $stamped = eval {
			&subs::db_update('stage_room', { uuid => $target_uuid }, { name => $row->{'name'} });
		};
		return { ok => 0, error => 'the room has no uuid to tombstone' } unless $stamped;
	}
	return { ok => 0, error => 'the delete could not be recorded for sync' }
		unless _stage_tombstone('stage_room', $target_uuid, $target_name);
	my $removed = eval { &subs::db_delete('stage_room', { uuid => $target_uuid }) };
	return { ok => 0, error => 'the room could not be deleted' } unless $removed;
	return {
		ok => 1, deleted => 1, table => 'stage_room',
		uuid => $target_uuid, name => $target_name, count => _room_count(),
	};
}

# Every key a room is known by: the stored name, its aliases, and any other
# room's keys when this name is one of theirs. A name no room record names
# answers just its own key.
sub stage_room_keys {
	my ($name) = @_;
	my $key = _scene_key($name);
	my %keys = length $key ? ($key => 1) : ();
	return [] unless length $key;
	my $rooms = stage_room_list();
	for my $room ( @{ $rooms } ) {
		next unless ref $room eq 'HASH';
		my $canonical = _scene_key($room->{'name'} // '');
		my @aliases = map { !ref $_ ? _scene_key($_) : '' }
			@{ ref $room->{'aliases'} eq 'ARRAY' ? $room->{'aliases'} : [] };
		my %all = map { $_ => 1 } grep { length } ($canonical, @aliases);
		next unless $all{$key};
		$keys{$_} = 1 for keys %all;
	}
	return [ sort keys %keys ];
}

# Do two room spellings name the same place? A stored room's aliases are the
# same place as its canonical name; otherwise the house's earlier rule stands -
# the exact key or one spelling's words contained in the other's. Empty means
# no narrowing, so an empty second argument matches any room.
sub stage_room_match {
	my ($a, $b) = @_;
	my $ka = _scene_key($a);
	my $kb = _scene_key($b);
	return 1 unless length $kb;
	return 0 unless length $ka;
	return 1 if $ka eq $kb;

	my $keys_a = stage_room_keys($ka);
	my $keys_b = stage_room_keys($kb);
	my %seen_b = map { $_ => 1 } @{ $keys_b };
	for my $key ( @{ $keys_a } ) {
		return 1 if $seen_b{$key};
	}

	my %ta = map { $_ => 1 } grep { length } split /_+/, $ka;
	my %tb = map { $_ => 1 } grep { length } split /_+/, $kb;
	return 0 unless %ta && %tb;
	my $a_subset = !grep { !$tb{$_} } keys %ta;
	my $b_subset = !grep { !$ta{$_} } keys %tb;
	return 1 if $a_subset || $b_subset;
	# A misspelled room or alias still names the place when the words are one
	# slip apart ("living rom", "lounje"); no clear match stays distinct.
	foreach my $ka_key ( @{ $keys_a } ) {
		foreach my $kb_key ( @{ $keys_b } ) {
			return 1 if &subs::guide_name_near_score($kb_key, $ka_key) >= 0.75;
		}
	}
	return 0;
}

# ---------------------------------------------------------------- shows
# A show is a named cue list; each cue names a scene and its runtime options.
# The definition is house-wide and versioned like a scene. The cue position and
# the held flag are per-machine state, kept by JawnOS::Stage::Show.

my %SHOW_CUE_BOOL = map { $_ => 1 } qw(critical late_night force);

# Wall-clock seconds of day from 'HH:MM' or 'HH:MM:SS'. undef when malformed.
sub _clock_seconds {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	return undef unless $text =~ /^(\d{1,2}):(\d{2})(?::(\d{2}))?$/;
	my ($h, $m, $s) = (0 + $1, 0 + $2, defined $3 ? 0 + $3 : 0);
	return undef if $h > 23 || $m > 59 || $s > 59;
	return $h * 3600 + $m * 60 + $s;
}

sub _clock_text {
	my ($secs) = @_;
	$secs = 0 + ($secs // 0);
	$secs %= 86400;
	return sprintf('%02d:%02d:%02d', int($secs / 3600), int(($secs % 3600) / 60), $secs % 60);
}

# Show timecode seconds from 'HH:MM:SS' or 'HH:MM:SS:FF' at `fps` frames a second.
sub _timecode_seconds {
	my ($text, $fps) = @_;
	return undef unless defined $text && !ref $text;
	$fps = 25 unless defined $fps && !ref $fps && "$fps" =~ /^\d+(?:\.\d+)?$/ && $fps > 0;
	if ($text =~ /^(\d+):(\d{2}):(\d{2}):(\d{2})$/) {
		my ($h, $m, $s, $f) = (0 + $1, 0 + $2, 0 + $3, 0 + $4);
		return undef if $m > 59 || $s > 59 || $f >= $fps;
		return $h * 3600 + $m * 60 + $s + $f / $fps;
	}
	return undef unless $text =~ /^(\d+):(\d{2}):(\d{2})$/;
	my ($h, $m, $s) = (0 + $1, 0 + $2, 0 + $3);
	return undef if $m > 59 || $s > 59;
	return $h * 3600 + $m * 60 + $s;
}

sub _timecode_text {
	my ($secs, $fps) = @_;
	$secs = 0 + ($secs // 0);
	$secs = 0 if $secs < 0;
	$fps = 25 unless defined $fps && !ref $fps && "$fps" =~ /^\d+(?:\.\d+)?$/ && $fps > 0;
	my $whole = int($secs + 1e-9);
	my $frames = int(($secs - $whole) * $fps + 0.5);
	if ($frames >= $fps) { $whole += 1; $frames = 0; }
	my $h = int($whole / 3600);
	my $m = int(($whole % 3600) / 60);
	my $s = $whole % 60;
	return $frames
		? sprintf('%02d:%02d:%02d:%02d', $h, $m, $s, $frames)
		: sprintf('%02d:%02d:%02d', $h, $m, $s);
}

sub _show_flag {
	my ($value, $default) = @_;
	return $default unless defined $value && !ref $value;
	my $text = lc _text($value);
	return 1 if $text =~ /^(?:1|yes|on|true)$/;
	return 0 if $text =~ /^(?:0|no|off|false)$/;
	return $default;
}

sub _show_from_row {
	my ($row) = @_;
	my $show = _decode_hash($row->{'payload'});
	$show->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
	$show->{'version'} = 0 + $row->{'version'} if defined $row->{'version'} && !ref $row->{'version'};
	$show->{'updated'} = $row->{'updated'} if defined $row->{'updated'} && length $row->{'updated'};
	$show->{'room'} = '' unless defined $show->{'room'} && !ref $show->{'room'};
	$show->{'cues'} = [] unless ref $show->{'cues'} eq 'ARRAY';
	return $show;
}

sub _show_row {
	my ($show, $position) = @_;
	my %payload = %{ $show };
	delete @payload{qw(name version updated position uuid server_time ost)};
	my %row = (
		name    => $show->{'name'},
		payload => encode_json(\%payload),
	);
	$row{'position'} = $position if defined $position;
	$row{'version'} = 0 + $show->{'version'} if defined $show->{'version'} && !ref $show->{'version'};
	$row{'updated'} = $show->{'updated'} if defined $show->{'updated'} && !ref $show->{'updated'} && length $show->{'updated'};
	return \%row;
}

sub _show_count {
	my $row = eval { &subs::db_query('select count(*) as c from stage_show')->hashes->[0] };
	return $row ? 0 + ($row->{'c'} || 0) : 0;
}

sub _show_insert {
	my ($show, $position) = @_;
	my $row = _show_row($show, $position);
	$row->{'uuid'} = _uuid();
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_insert('stage_show', $row) ? 1 : 0 } ? 1 : 0;
}

sub _show_update {
	my ($show, $name) = @_;
	my $row = _show_row($show, undef);
	$row->{'server_time'} = _now();
	$row->{'ost'} = _now();
	return eval { &subs::db_update('stage_show', $row, { name => $name }) ? 1 : 0 } ? 1 : 0;
}

sub stage_show_list {
	_ensure_schema();
	my $deleted = _stage_tombstones('stage_show');
	my $rows = eval { &subs::db_query('select * from stage_show order by position, rowid')->hashes } || [];
	my @shows;
	for my $row ( @{ $rows } ) {
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _text($row->{'uuid'}) };
		push @shows, _show_from_row($row);
	}
	return \@shows;
}

sub stage_show_get {
	my ($name) = @_;
	my $key = _scene_key($name);
	return undef unless length $key;
	my $shows = stage_show_list();
	for my $show ( @{ $shows } ) {
		return $show if _scene_key($show->{'name'} // '') eq $key;
	}
	return undef;
}

sub stage_show_save {
	my ($show) = @_;
	return { ok => 0, error => 'a show must be an object' } unless ref $show eq 'HASH';
	my $name = _scene_key($show->{'name'} // '');
	return { ok => 0, error => 'a show needs a name' } unless length $name;

	_ensure_schema();
	my $deleted = _stage_tombstones('stage_show');
	my $rows = eval { &subs::db_query('select * from stage_show order by position, rowid')->hashes } || [];
	my ($stored_row) = grep {
		ref $_ eq 'HASH'
			&& _scene_key($_->{'name'} // '') eq $name
			&& !(defined $_->{'uuid'} && $deleted->{'uuid'}{ _text($_->{'uuid'}) })
	} @{ $rows };
	my $row = $stored_row ? _show_from_row($stored_row) : undef;

	if ($row && defined $show->{'version'} && !ref $show->{'version'}
		&& defined $row->{'version'} && !ref $row->{'version'}
		&& 0 + $show->{'version'} != 0 + $row->{'version'}) {
		return {
			ok      => 0,
			stale   => 1,
			error   => "show '$name' is at version " . (0 + $row->{'version'}),
			version => 0 + $row->{'version'},
			show    => $row,
		};
	}

	my %merged = $row ? (%{ $row }, %{ $show }) : %{ $show };
	$merged{'name'} = $name;
	if (exists $show->{'room'}) {
		return { ok => 0, error => 'the room must be a name' } if ref $show->{'room'};
		$merged{'room'} = _scene_key($show->{'room'});
	}
	elsif (!$row) {
		$merged{'room'} = '';
	}

	my @cues;
	if (exists $show->{'cues'}) {
		return { ok => 0, error => 'cues must be a list' }
			unless ref $show->{'cues'} eq 'ARRAY';
		my $number = 0;
		for my $raw ( @{ $show->{'cues'} } ) {
			$number++;
			return { ok => 0, error => "cue $number must be an object" }
				unless ref $raw eq 'HASH';
			my $scene = _scene_key($raw->{'scene'} // '');
			return { ok => 0, error => "cue $number needs a scene" }
				unless length $scene;
			my %cue = %{ $raw };
			$cue{'scene'} = $scene;
			for my $field (qw(name room mode requested)) {
				next unless exists $cue{$field};
				$cue{$field} = _scene_key($cue{$field});
			}
			for my $field (qw(music_query machine)) {
				$cue{$field} = _text($cue{$field}) if exists $cue{$field};
			}
			for my $field ( keys %SHOW_CUE_BOOL ) {
				next unless exists $cue{$field};
				my $default = $field eq 'critical' ? 1 : 0;
				$cue{$field} = _show_flag($cue{$field}, $default);
			}
			# A cue can follow the audio transport instead of waiting for
			# a manual GO. A bare number is seconds from the track start; an
			# object carries `at` (or `seconds`), or a 1-based `bar`/`beat`
			# with `bpm` (default 120) and `beats_per_bar` (default 4). The
			# show runner turns it into seconds; the store only validates
			# the numbers so a bad marker never reaches the runner.
			if (exists $cue{'follow'}) {
				my $raw = $cue{'follow'};
				if (!defined $raw) {
					return { ok => 0, error => "cue $number follow must be a number of seconds or an object" };
				}
				if (!ref $raw) {
					return { ok => 0, error => "cue $number follow '$raw' is not a non-negative number of seconds" }
						unless "$raw" =~ /^\d+(?:\.\d+)?$/;
					$cue{'follow'} = { at => 0 + $raw };
				}
				elsif (ref $raw eq 'HASH') {
					my %follow = %{ $raw };
					for my $field (qw(at seconds beat bar bpm beats_per_bar)) {
						next unless exists $follow{$field};
						return { ok => 0, error => "cue $number follow field '$field' must be a non-negative number" }
							if ref $follow{$field} || "$follow{$field}" !~ /^\d+(?:\.\d+)?$/;
						$follow{$field} = 0 + $follow{$field};
					}
					for my $field (qw(bpm beats_per_bar)) {
						next unless exists $follow{$field};
						return { ok => 0, error => "cue $number follow field '$field' must be greater than zero" }
							if $follow{$field} <= 0;
					}
					for my $field (qw(beat bar)) {
						next unless exists $follow{$field};
						return { ok => 0, error => "cue $number follow field '$field' counts from 1" }
							if $follow{$field} < 1;
					}
					return { ok => 0, error => "cue $number follow needs at, beat or bar" }
						unless exists $follow{'at'} || exists $follow{'seconds'}
							|| exists $follow{'beat'} || exists $follow{'bar'};
					$cue{'follow'} = \%follow;
				}
				else {
					return { ok => 0, error => "cue $number follow must be a number of seconds or an object" };
				}
			}
			# A cue may be timed by the wall clock (`time`, HH:MM[:SS]) or by
			# a show timecode (`timecode`, HH:MM:SS[:FF] with `fps`, default
			# 25) instead of waiting for a manual GO or the audio transport.
			# The store validates and normalizes the spelling; the show runner
			# compares it on the tick.
			if (exists $cue{'time'} && exists $cue{'timecode'}) {
				return { ok => 0, error => "cue $number cannot carry both time and timecode" };
			}
			if (exists $cue{'time'}) {
				my $raw = $cue{'time'};
				my $secs = defined $raw && !ref $raw ? _clock_seconds(_text($raw)) : undef;
				return { ok => 0, error => "cue $number time must be HH:MM or HH:MM:SS" } unless defined $secs;
				$cue{'time'} = _clock_text($secs);
			}
			if (exists $cue{'timecode'}) {
				my $raw = $cue{'timecode'};
				my $fps = 25;
				if (exists $cue{'fps'}) {
					return { ok => 0, error => "cue $number fps must be a positive number" }
						unless defined $cue{'fps'} && !ref $cue{'fps'}
							&& "$cue{'fps'}" =~ /^\d+(?:\.\d+)?$/ && $cue{'fps'} > 0;
					$fps = 0 + $cue{'fps'};
				}
				my $secs = defined $raw && !ref $raw ? _timecode_seconds(_text($raw), $fps) : undef;
				return { ok => 0, error => "cue $number timecode must be HH:MM:SS or HH:MM:SS:FF" } unless defined $secs;
				$cue{'timecode'} = _timecode_text($secs, $fps);
				$cue{'fps'} = $fps if exists $cue{'fps'};
			}
			push @cues, \%cue;
		}
		$merged{'cues'} = \@cues;
	}
	elsif (!$row) {
		$merged{'cues'} = [];
	}

	$merged{'version'} = $row ? 0 + ($row->{'version'} // 0) + 1 : 1;
	$merged{'updated'} = _now();

	my $ok = $stored_row
		? _show_update(\%merged, $name)
		: _show_insert(\%merged, _show_count());
	return { ok => 0, error => 'the show could not be saved' } unless $ok;
	return { ok => 1, show => \%merged, count => _show_count() };
}

sub stage_show_delete {
	my ($spec) = @_;
	$spec = { name => $spec } unless ref $spec eq 'HASH';
	my $name = _scene_key($spec->{'name'} // '');
	my $uuid = _text($spec->{'uuid'});
	return { ok => 0, error => 'a show delete needs a name or a uuid' }
		unless length $name || length $uuid;

	_ensure_schema();
	my $deleted = _stage_tombstones('stage_show');
	my $rows = eval { &subs::db_query('select uuid, name from stage_show order by position, rowid')->hashes } || [];
	my $row;
	for my $candidate ( @{ $rows } ) {
		next unless ref $candidate eq 'HASH';
		if (length $uuid) {
			next unless _text($candidate->{'uuid'}) eq $uuid;
		}
		else {
			next unless _scene_key($candidate->{'name'} // '') eq $name;
		}
		$row = $candidate;
		last;
	}
	unless ($row) {
		my $held = (length $uuid && $deleted->{'uuid'}{$uuid})
			|| (length $name && $deleted->{'name'}{$name});
		return {
			ok => 1, deleted => 0, already => 1, table => 'stage_show',
			name => $name, uuid => $uuid, count => _show_count(),
		} if $held;
		return { ok => 0, error => length $uuid
			? 'no stored show has that uuid'
			: "no show named '$name'" };
	}
	my $target_uuid = _text($row->{'uuid'});
	my $target_name = _scene_key($row->{'name'} // '');
	if (!length $target_uuid) {
		$target_uuid = _uuid();
		my $stamped = eval {
			&subs::db_update('stage_show', { uuid => $target_uuid }, { name => $row->{'name'} });
		};
		return { ok => 0, error => 'the show has no uuid to tombstone' } unless $stamped;
	}
	return { ok => 0, error => 'the delete could not be recorded for sync' }
		unless _stage_tombstone('stage_show', $target_uuid, $target_name);
	my $removed = eval { &subs::db_delete('stage_show', { uuid => $target_uuid }) };
	return { ok => 0, error => 'the show could not be deleted' } unless $removed;
	return {
		ok => 1, deleted => 1, table => 'stage_show',
		uuid => $target_uuid, name => $target_name, count => _show_count(),
	};
}

1;
