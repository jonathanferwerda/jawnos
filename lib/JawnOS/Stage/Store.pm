package JawnOS::Stage::Store;

# Stage's first store: scenes, modes and runs kept as settings collections.
#
# The roadmap proposes real `stage_scene`/`stage_mode`/`stage_run` tables
# (docs/stage-roadmap.md §10.1) and allows a first cut as a setting, the way the
# audio plan and the cards lists started. This is that first cut. Every entry is
# a JSON value on the settings table, so the house's existing sync, backup and
# per-device scope rules apply without a migration:
#
#   app => 'stage', setting => 'stage_scene', device => 'all'
#   app => 'stage', setting => 'stage_mode',  device => 'all'
#   app => 'stage', setting => 'stage_run',   device => <current signatorial>
#
# Definitions are house-wide; a run is the machine that ran it. The public API
# (`stage_scene_list/get/save`, `stage_mode_list/save`, `stage_run_list/save`)
# is deliberately table-shaped so the later migration can replace the storage
# under it without changing a caller: a scene is already a named hash with a
# `name`, `kind`, `room`, `mode`, `modes`, `params` and `steps` array.
#
# The seeded scenes are returned when no scene row exists yet. They are *not*
# written by a read; the first save writes the seed plus the new scene, so a GET
# stays a GET. A later slice that can delete every scene will need a tombstone or
# the real table, because an empty stored list currently reads as "seed me".
#
# The resolver in JawnOS::Stage::Mode remains the authority on a mode's
# precedence and validation. `stage_mode_list`/`stage_mode_save` are the stored
# catalogue; the runner hands that list to the resolver as `definitions`, so a
# valid stored mode overrides its compiled names. An entry the resolver cannot
# read is ignored and reported in `definition_errors`, never applied in part.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);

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

# The identity a run belongs to. Definitions are house-wide; a run is this
# machine's own record, so the settings row carries the signatorial. A house
# whose identity is not established yet still gets a usable local key.
sub stage_store_machine {
	my $sign = eval { &subs::signatorial_designer() };
	$sign = '' unless defined $sign && !ref $sign;
	$sign =~ s/^\s+|\s+$//g;
	return length $sign ? $sign : 'local';
}

# ---- the raw collection ----------------------------------------------------

sub _raw {
	my ($setting, $device) = @_;
	$device = 'all' unless defined $device && length $device;
	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $setting,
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
	my ($setting, $device, $list) = @_;
	my $ok = eval {
		&subs::setting_setter({
			app     => 'stage',
			setting => $setting,
			device  => $device,
			value   => encode_json($list),
		});
		1;
	};
	return $ok ? 1 : 0;
}

# A scene key is the stored name in the house's own spelling. A person and the
# Guide may name a scene either way ("Watch Movie" or "watch_movie").
sub _scene_key {
	my ($name) = @_;
	$name = eval { &subs::unformat_name($name) } // '';
	return $name;
}

sub _scene_match {
	my ($scene, $key, $room_key) = @_;
	return 0 unless ref $scene eq 'HASH';
	return 0 unless _scene_key($scene->{'name'} // '') eq $key;
	return 1 unless length $room_key;
	return _scene_key($scene->{'room'} // '') eq $room_key ? 1 : 0;
}

# The stored scenes, or the seed when the row is absent. The caller gets a fresh
# list (a decoded JSON tree or a new seed), so it can edit its copy freely.
sub stage_scene_list {
	my @stored = @{ _list_from_raw(_raw('stage_scene')) };
	return \@stored if @stored;
	return stage_scene_seed();
}

sub stage_scene_get {
	my ($name, $room) = @_;
	my $key = _scene_key($name);
	return undef unless length $key;
	my $room_key = defined $room && length $room ? _scene_key($room) : '';
	my $scenes = stage_scene_list();
	my ($scene) = grep { _scene_match($_, $key, $room_key) } @{ $scenes };
	return $scene;
}

# Save one scene, keyed by its name. The first save starts from the seed when the
# row is absent, so the three sample scenes stay until a later slice can delete
# them. A save replaces the same name in place and increments `version`.
sub stage_scene_save {
	my ($scene) = @_;
	return { ok => 0, error => 'a scene must be an object' } unless ref $scene eq 'HASH';

	my $name = _scene_key($scene->{'name'} // '');
	return { ok => 0, error => 'a scene needs a name' } unless length $name;

	my $list = stage_scene_list();
	my $saved;
	for my $row ( @{ $list } ) {
		next unless _scene_key($row->{'name'} // '') eq $name;
		# A save may carry the whole scene or only the fields it changes.
		# Start from the stored row so an omitted `steps`/`modes`/`params`
		# is kept rather than silently cleared.
		my %merged = (%{ $row }, %{ $scene });
		$merged{'name'} = $name;
		$merged{'kind'} = 'home' unless defined $merged{'kind'} && length $merged{'kind'};
		$merged{'room'} = '' unless defined $merged{'room'} && !ref $merged{'room'};
		$merged{'mode'} = 'movie' unless defined $merged{'mode'} && length $merged{'mode'};
		$merged{'modes'} = [] unless ref $merged{'modes'} eq 'ARRAY';
		$merged{'params'} = [] unless ref $merged{'params'} eq 'ARRAY';
		$merged{'steps'} = [] unless ref $merged{'steps'} eq 'ARRAY';
		$merged{'version'} = 0 + ($row->{'version'} // 0) + 1;
		$merged{'updated'} = &subs::rightNow();
		%{ $row } = %merged;
		$saved = $row;
		last;
	}
	unless ($saved) {
		my %fresh = %{ $scene };
		$fresh{'name'} = $name;
		$fresh{'kind'} = 'home' unless defined $fresh{'kind'} && length $fresh{'kind'};
		$fresh{'room'} = '' unless defined $fresh{'room'} && !ref $fresh{'room'};
		$fresh{'mode'} = 'movie' unless defined $fresh{'mode'} && length $fresh{'mode'};
		$fresh{'modes'} = [] unless ref $fresh{'modes'} eq 'ARRAY';
		$fresh{'params'} = [] unless ref $fresh{'params'} eq 'ARRAY';
		$fresh{'steps'} = [] unless ref $fresh{'steps'} eq 'ARRAY';
		$fresh{'version'} = 1;
		$fresh{'updated'} = &subs::rightNow();
		push @{ $list }, \%fresh;
		$saved = $list->[-1];
	}

	return { ok => 0, error => 'the scene could not be saved' }
		unless _write('stage_scene', 'all', $list);
	return { ok => 1, scene => $saved, count => scalar @{ $list } };
}

# ---- modes ----------------------------------------------------------------

# The compiled table is the first catalogue, the same way the seed is the first
# scene list. A stored mode overrides its compiled names for the page and the
# future console; the resolver still owns the effective values.
sub stage_mode_list {
	my @stored = @{ _list_from_raw(_raw('stage_mode')) };
	return \@stored if @stored;
	require JawnOS::Stage::Mode;
	my %definitions = JawnOS::Stage::Mode::stage_mode_definitions();
	return [
		map {
			my %row = %{ $definitions{$_} };
			{ name => $_, %row };
		} sort keys %definitions
	];
}

sub stage_mode_get {
	my ($name) = @_;
	my $key = _scene_key($name);
	return undef unless length $key;
	my ($mode) = grep { _scene_key($_->{'name'} // '') eq $key } @{ stage_mode_list() };
	return $mode;
}

sub stage_mode_save {
	my ($mode) = @_;
	return { ok => 0, error => 'a mode must be an object' } unless ref $mode eq 'HASH';

	my $name = _scene_key($mode->{'name'} // '');
	return { ok => 0, error => 'a mode needs a name' } unless length $name;

	my $list = stage_mode_list();
	my $found;
	for my $row ( @{ $list } ) {
		next unless _scene_key($row->{'name'} // '') eq $name;
		my %merged = (%{ $row }, %{ $mode });
		$merged{'name'} = $name;
		$merged{'version'} = 0 + ($row->{'version'} // 0) + 1;
		$merged{'updated'} = &subs::rightNow();
		%{ $row } = %merged;
		$found = 1;
		last;
	}
	unless ($found) {
		my %saved = %{ $mode };
		$saved{'name'} = $name;
		$saved{'layer'} = 'room' unless defined $saved{'layer'} && length $saved{'layer'};
		$saved{'version'} = 1;
		$saved{'updated'} = &subs::rightNow();
		push @{ $list }, \%saved;
	}

	return { ok => 0, error => 'the mode could not be saved' }
		unless _write('stage_mode', 'all', $list);
	return { ok => 1, mode => (stage_mode_get($name) // {}), count => scalar @{ $list } };
}

# ---- runs -----------------------------------------------------------------

# Newest first. A run is this machine's record, so the settings row is keyed by
# the signatorial, not 'all'.
sub stage_run_list {
	return _list_from_raw(_raw('stage_run', stage_store_machine()));
}

sub stage_run_save {
	my ($run) = @_;
	return { ok => 0, error => 'a run must be an object' } unless ref $run eq 'HASH';

	my $machine = stage_store_machine();
	my %saved = %{ $run };
	$saved{'machine'} = $machine unless defined $saved{'machine'} && length $saved{'machine'};

	my $list = stage_run_list();
	unshift @{ $list }, \%saved;
	splice @{ $list }, 20 if scalar @{ $list } > 20;

	return { ok => 0, error => 'the run could not be saved' }
		unless _write('stage_run', $machine, $list);
	return { ok => 1, run => $list->[0], count => scalar @{ $list } };
}

1;
