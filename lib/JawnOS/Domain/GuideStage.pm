package subs;

# The Guide's Stage answers: the Stage panel's own stored record - the
# scenes it lists (name, room, kind and mode), what one scene does step by
# step as the scene editor shows it, the device registry the panel lists
# (name, room, kind, driver, capabilities and any stored state), the mode
# catalogue, the show cue lists with their cues, the newest runs kept on this
# machine, and counts. Read-only and bounded.
#
# Sources are the same stored sources the panel reads, read directly and
# never through a Manager sub (t/49): the stage_scene, stage_device,
# stage_mode, stage_show and stage_run tables the Stage store and registry
# keep (with their `single` sync tombstones honoured, and the legacy settings
# collections - stage_scene, stage_device, stage_mode, stage_run - read
# for any name the tables do not yet hold, exactly as the store's list
# reads overlay them). An empty scene table reads as the store's seed and
# an empty mode table as the compiled mode catalogue, the same fallbacks
# the panel shows; those two are pure data tables in
# JawnOS::Stage::Store::stage_scene_seed and
# JawnOS::Stage::Mode::stage_mode_definitions, called here only for that
# data. Runs are this machine's own rows, keyed by
# subs::signatorial_designer as stage_store_machine keys them. Shows are
# house-wide definitions, so every machine reads the same cue lists; the cue
# position and held flag stay this machine's Show state and are not read here.
#
# This module never calls the store's list/save helpers (a list there
# backfills legacy rows into the tables - this read writes nothing), the
# runner, the driver, the remote/IR code paths, or any Manager sub: it
# never runs a scene, sends a device command, learns or sends an IR code,
# or actuates anything. Modes with no stored source are declined with
# that reason: a live "currently running" scene or live device state
# (runs are instant and recorded, device state reads are live driver
# probes), the Remote pill's emitters and code catalogue (live board
# reads), and the Mixer's live fader/engine readings. House lights and
# climate belong to the House app, music playback to Music, travel
# places to Travel and embedded boards to Embedded - a scene's own music
# or mixer steps are described in the one-scene answer, never run here.
# Writing stays with the staged stage run_scene action through
# help::stage_intent_plan; device credentials_ref values, remotes maps
# and driver-specific fields are never read into speech.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_stage_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_stage_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_stage_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $when = eval { localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p') };
	return 'an unknown time' unless defined $when;
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

# The panel's reading of a stored key ("watch_movie" -> "Watch Movie"),
# with a plain fallback for a bare process.
sub _guide_stage_pretty {
	my ($v) = @_;
	my $pretty = eval { &subs::format_name($v) };
	if (defined $pretty && !ref $pretty && length $pretty) {
		return $pretty;
	}
	my $text = _guide_stage_clean($v);
	$text =~ s/_/ /g;
	return $text;
}

sub _guide_stage_key {
	my ($v) = @_;
	return '' if !defined $v || ref $v;
	my $key = eval { &subs::unformat_name("$v") };
	return $key if defined $key && !ref $key;
	my $text = lc "$v";
	$text =~ s/[\x00-\x1f\x7f]+//g;
	$text =~ s/\s+/_/g;
	$text =~ s/_+/_/g;
	$text =~ s/^_+|_+$//g;
	return $text;
}

sub _guide_stage_decode_hash {
	my ($raw) = @_;
	return {} unless defined $raw && !ref $raw && length $raw;
	my $hash = eval { decode_json($raw) };
	return ref $hash eq 'HASH' ? $hash : {};
}

sub _guide_stage_decode_list {
	my ($raw) = @_;
	return [] unless defined $raw && !ref $raw && length $raw;
	my $list = eval { decode_json($raw) };
	return [] unless ref $list eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{$list} ];
}

sub _guide_stage_tombstones {
	my ($table) = @_;
	my %deleted = (uuid => {}, name => {});
	my $rows = eval {
		&subs::db_query(
			q{select uuid, additional from sync_log where tbl = ? and coalesce(scope, '') = 'single'},
			$table,
		)->hashes;
	} || [];
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $uuid = _guide_stage_clean($row->{'uuid'} // '');
		$deleted{'uuid'}{$uuid} = 1 if length $uuid;
		my $extra = _guide_stage_decode_hash($row->{'additional'} // '');
		my $name = _guide_stage_key($extra->{'name'} // '');
		$deleted{'name'}{$name} = 1 if length $name;
	}
	return \%deleted;
}

sub _guide_stage_legacy {
	my ($setting, $device) = @_;
	$device = 'all' unless defined $device && length $device;
	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $setting,
			device  => $device,
		});
	};
	return _guide_stage_decode_list((defined $raw && !ref $raw) ? "$raw" : '');
}

sub _guide_stage_machine {
	my $sign = eval { &subs::signatorial_designer() };
	$sign = _guide_stage_clean($sign);
	return length $sign ? $sign : 'local';
}

# The stored scenes: table rows (payload plus the indexed columns, as
# _scene_from_row rebuilds them), minus tombstoned rows, plus any legacy
# settings name the table does not hold. An empty result reads as the
# store's seed, minus tombstoned names - the panel's own fallback.
sub _guide_stage_seed_scenes {
	my $seed = eval {
		require JawnOS::Stage::Store;
		JawnOS::Stage::Store::stage_scene_seed();
	};
	return ref $seed eq 'ARRAY' ? $seed : [
		{ name => 'watch_movie', kind => 'home', room => 'living room', mode => 'movie', modes => [ qw(action dialogue night) ], params => [], steps => [] },
		{ name => 'music_in_the_kitchen', kind => 'home', room => 'kitchen', mode => 'music', modes => [ qw(background dinner party) ], params => [ qw(music_query machine) ], steps => [ { type => 'music', query => '{music_query}', machine => '{machine}' } ] },
		{ name => 'party', kind => 'home', room => 'living room', mode => 'party', modes => [], params => [], steps => [] },
	];
}

sub _guide_stage_scenes {
	my $deleted = _guide_stage_tombstones('stage_scene');
	my $rows = eval { &subs::db_query('select * from stage_scene order by position, rowid')->hashes } || [];
	my @scenes;
	my %have;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _guide_stage_clean($row->{'uuid'}) };
		my $scene = _guide_stage_decode_hash($row->{'payload'} // '');
		$scene->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
		$scene->{'kind'} = $row->{'kind'} if defined $row->{'kind'} && length $row->{'kind'};
		$scene->{'room'} = $row->{'room'} if defined $row->{'room'} && !ref $row->{'room'};
		$scene->{'mode'} = $row->{'mode'} if defined $row->{'mode'} && length $row->{'mode'};
		$scene->{'version'} = 0 + $row->{'version'} if defined $row->{'version'} && !ref $row->{'version'};
		$scene->{'kind'} = 'home' unless defined $scene->{'kind'} && !ref $scene->{'kind'} && length $scene->{'kind'};
		$scene->{'room'} = '' unless defined $scene->{'room'} && !ref $scene->{'room'};
		$scene->{'mode'} = 'movie' unless defined $scene->{'mode'} && !ref $scene->{'mode'} && length $scene->{'mode'};
		next unless length _guide_stage_key($scene->{'name'} // '');
		$have{ _guide_stage_key($scene->{'name'}) } = 1;
		push @scenes, $scene;
	}
	foreach my $legacy (@{ _guide_stage_legacy('stage_scene', 'all') }) {
		my $key = _guide_stage_key($legacy->{'name'} // '');
		next unless length $key;
		next if $deleted->{'name'}{$key};
		next if $have{$key}++;
		push @scenes, $legacy;
	}
	return \@scenes if @scenes;
	my @seed = grep {
		my $key = _guide_stage_key($_->{'name'} // '');
		length $key && !$deleted->{'name'}{$key}
			&& !$deleted->{'uuid'}{ 'stage_scene_seed_' . $key }
	} @{ _guide_stage_seed_scenes() };
	return \@seed;
}

# The stored devices: table rows rebuilt as _device_from_row rebuilds
# them, minus tombstoned rows. With no stored row, the legacy settings
# collection is the registry (the store backfills it on its next list);
# an empty registry is a real answer, never seeded hardware.
sub _guide_stage_devices {
	my $deleted = _guide_stage_tombstones('stage_device');
	my $rows = eval { &subs::db_query('select * from stage_device order by position, rowid')->hashes } || [];
	my @devices;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _guide_stage_clean($row->{'uuid'}) };
		my $device = _guide_stage_decode_hash($row->{'payload'} // '');
		$device->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
		$device->{'room'} = $row->{'room'} if defined $row->{'room'} && !ref $row->{'room'};
		$device->{'kind'} = $row->{'kind'} if defined $row->{'kind'} && length $row->{'kind'};
		$device->{'driver'} = $row->{'driver'} if defined $row->{'driver'} && length $row->{'driver'};
		next unless length _guide_stage_key($device->{'name'} // '');
		push @devices, $device;
	}
	return \@devices if @devices;
	my @legacy = grep {
		my $key = _guide_stage_key($_->{'name'} // '');
		length $key && !$deleted->{'name'}{$key}
	} @{ _guide_stage_legacy('stage_device', 'all') };
	return \@legacy;
}

# The mode catalogue: stored rows (values plus name/layer, as
# _mode_from_row rebuilds them), minus tombstones, plus legacy-only
# names; empty reads as the compiled definitions, minus tombstones.
sub _guide_stage_compiled_modes {
	my $defs = eval {
		require JawnOS::Stage::Mode;
		scalar JawnOS::Stage::Mode::stage_mode_definitions();
	};
	return [] unless ref $defs eq 'HASH';
	return [
		map {
			my %row = ref $defs->{$_} eq 'HASH' ? %{ $defs->{$_} } : ();
			{ name => $_, %row }
		} sort keys %{$defs}
	];
}

sub _guide_stage_modes {
	my $deleted = _guide_stage_tombstones('stage_mode');
	my $rows = eval { &subs::db_query('select * from stage_mode order by priority, rowid')->hashes } || [];
	my @modes;
	my %have;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _guide_stage_clean($row->{'uuid'}) };
		my $mode = _guide_stage_decode_hash($row->{'values'} // '');
		my $constraints = _guide_stage_decode_hash($row->{'constraints'} // '');
		$mode->{'constraints'} = $constraints if %{ $constraints };
		$mode->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
		$mode->{'layer'} = $row->{'layer'} if defined $row->{'layer'} && length $row->{'layer'};
		$mode->{'layer'} = 'room' unless defined $mode->{'layer'} && !ref $mode->{'layer'} && length $mode->{'layer'};
		next unless length _guide_stage_key($mode->{'name'} // '');
		$have{ _guide_stage_key($mode->{'name'}) } = 1;
		push @modes, $mode;
	}
	foreach my $legacy (@{ _guide_stage_legacy('stage_mode', 'all') }) {
		my $key = _guide_stage_key($legacy->{'name'} // '');
		next unless length $key;
		next if $deleted->{'name'}{$key};
		next if $have{$key}++;
		push @modes, $legacy;
	}
	return \@modes if @modes;
	return [
		grep { !$deleted->{'name'}{ _guide_stage_key($_->{'name'} // '') } }
			@{ _guide_stage_compiled_modes() }
	];
}

# The stored show cue lists (house-wide), rows rebuilt as _show_from_row does,
# minus tombstoned rows. A show with no cues is a real answer.
sub _guide_stage_shows {
	my $deleted = _guide_stage_tombstones('stage_show');
	my $rows = eval { &subs::db_query('select * from stage_show order by position, rowid')->hashes } || [];
	my @shows;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next if defined $row->{'uuid'} && $deleted->{'uuid'}{ _guide_stage_clean($row->{'uuid'}) };
		my $show = _guide_stage_decode_hash($row->{'payload'} // '');
		$show->{'name'} = $row->{'name'} if defined $row->{'name'} && length $row->{'name'};
		$show->{'room'} = '' unless defined $show->{'room'} && !ref $show->{'room'};
		$show->{'cues'} = [] unless ref $show->{'cues'} eq 'ARRAY';
		$show->{'version'} = 0 + $row->{'version'} if defined $row->{'version'} && !ref $row->{'version'};
		next unless length _guide_stage_key($show->{'name'} // '');
		push @shows, $show;
	}
	return \@shows;
}

# This machine's runs, newest first, as _run_from_row rebuilds them.
# With no row for this machine, the legacy settings collection (kept
# newest first) is the record.
sub _guide_stage_runs {
	my $machine = _guide_stage_machine();
	my $rows = eval {
		&subs::db_query(
			'select * from stage_run where machine = ? '
			. 'order by coalesce(cast(started as integer), 0) desc, rowid desc',
			$machine,
		)->hashes;
	} || [];
	my @runs;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $run = _guide_stage_decode_hash($row->{'result'} // '');
		$run->{'scene'} = $row->{'scene'} if !defined $run->{'scene'} && defined $row->{'scene'};
		$run->{'room'} = $row->{'room'} if !defined $run->{'room'} && defined $row->{'room'};
		$run->{'requested'} = $row->{'requested'} if !defined $run->{'requested'} && defined $row->{'requested'} && length $row->{'requested'};
		$run->{'started'} = $row->{'started'} if !defined $run->{'started'} && defined $row->{'started'};
		$run->{'finished'} = $row->{'finished'} if !defined $run->{'finished'} && defined $row->{'finished'};
		$run->{'ok'} = 0 + $row->{'ok'} if !defined $run->{'ok'} && defined $row->{'ok'};
		$run->{'machine'} = $row->{'machine'} if !defined $run->{'machine'} && defined $row->{'machine'} && length $row->{'machine'};
		$run->{'resolved'} = _guide_stage_decode_hash($row->{'resolved'} // '') if !ref $run->{'resolved'} && defined $row->{'resolved'};
		$run->{'steps'} = _guide_stage_decode_list($row->{'steps'} // '') if !ref $run->{'steps'} && defined $row->{'steps'};
		push @runs, $run;
	}
	return \@runs if @runs;
	return [ grep { ref $_ eq 'HASH' } @{ _guide_stage_legacy('stage_run', $machine) } ];
}

sub _guide_stage_room_matches {
	my ($have_room, $room_key) = @_;
	return 1 unless length $room_key;
	return 0 unless length $have_room;
	return 1 if $have_room eq $room_key;
	my %have = map { $_ => 1 } grep { length } split /_/, $have_room;
	my %query = map { $_ => 1 } grep { length } split /_/, $room_key;
	return 0 unless %have && %query;
	my $have_subset = !grep { !$query{$_} } keys %have;
	my $query_subset = !grep { !$have{$_} } keys %query;
	return 1 if $have_subset || $query_subset;
	return &subs::guide_name_near_score($room_key, $have_room) >= 0.75 ? 1 : 0;
}

# Name matching over stored rows, the alias index's own rule narrowed to
# what settles safely: an exact stored name (or a scene's explicit
# alias), optionally narrowed by room, wins; else every meaningful word
# of the ask must appear in one candidate's name, aliases or room.
# Several loose hits are ambiguous and settle nothing. kind is 'scene'
# or 'device'.
sub _guide_stage_find {
	my ($rows, $want, $room, $kind) = @_;
	$want = '' unless defined $want && !ref $want;
	$room = '' unless defined $room && !ref $room;
	my $needle = _guide_stage_key($want);
	my $room_key = _guide_stage_key($room);
	$rows = [] unless ref $rows eq 'ARRAY';

	my %generic = map { $_ => 1 } qw(scene stage device the a an my our this that);
	my $names_of = sub {
		my ($row) = @_;
		my @names = (_guide_stage_key($row->{'name'} // ''));
		if ($kind eq 'scene') {
			my $raw = ref $row->{'aliases'} eq 'ARRAY' ? $row->{'aliases'}
				: (defined $row->{'alias'} && !ref $row->{'alias'} ? [ $row->{'alias'} ] : []);
			push @names, map { _guide_stage_key($_) } grep { defined $_ && !ref $_ } @{$raw};
		}
		return grep { length } @names;
	};
	my $haystack_of = sub {
		my ($row) = @_;
		my @parts = ($names_of->($row), _guide_stage_key($row->{'room'} // ''));
		return join ' ', grep { length } @parts;
	};

	# Room narrowing first, when a room word is given on its own.
	my @pool = @{$rows};
	if (length $room_key) {
		@pool = grep { _guide_stage_room_matches(_guide_stage_key($_->{'room'} // ''), $room_key) } @pool;
		return (undef, 'none') unless @pool;
	}
	# A room-only ask ("in the kitchen") settles only on exactly one row.
	if (!length $needle) {
		return ($pool[0], 'loose') if @pool == 1;
		return (undef, 'ambiguous') if @pool > 1;
		return (undef, 'none');
	}

	my @exact = grep {
		my $row = $_;
		grep { $_ eq $needle } $names_of->($row)
	} @pool;
	return ($exact[0], 'exact') if @exact == 1;
	return (undef, 'ambiguous') if @exact > 1;

	my @tokens = grep { length && !$generic{$_} } split /_/, $needle;
	@tokens = ($needle) unless @tokens;
	my @hits;
	foreach my $row (@pool) {
		my $hay = $haystack_of->($row);
		my %have = map { $_ => 1 } grep { length } split / /, $hay;
		my $all = 1;
		foreach my $token (@tokens) {
			$all = 0 unless $have{$token};
		}
		push @hits, $row if $all;
	}
	return ($hits[0], 'loose') if @hits == 1;
	return (undef, 'ambiguous') if @hits > 1;

	# A short fragment of one name still settles ("mov" -> watch_movie).
	if (length($needle) >= 3) {
		my @frag = grep { index($haystack_of->($_), $needle) >= 0 } @pool;
		return ($frag[0], 'loose') if @frag == 1;
		return (undef, 'ambiguous') if @frag > 1;
	}
	return (undef, 'none');
}

# Try the ask whole first; a trailing "in the <room>" is tried as a room
# narrowing only when the whole ask settles nothing, so stored names
# that carry their room ("music in the kitchen") keep winning whole.
sub _guide_stage_find_named {
	my ($rows, $want, $room, $kind) = @_;
	my ($pick, $how) = _guide_stage_find($rows, $want, $room, $kind);
	return ($pick, $how) if $pick || ($how // '') eq 'ambiguous' || length(_guide_stage_clean($room));
	my $text = _guide_stage_clean($want);
	if ($text =~ /^(.+?)\s+in\s+(?:the\s+)?(.+)$/) {
		my ($name_part, $room_part) = ($1, $2);
		return _guide_stage_find($rows, $name_part, $room_part, $kind);
	}
	if ($text =~ /^in\s+(?:the\s+)?(.+)$/) {
		return _guide_stage_find($rows, '', $1, $kind);
	}
	return ($pick, $how);
}

sub _guide_stage_scalar {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $text = _guide_stage_clean("$v");
	$text = substr($text, 0, 60) if length($text) > 60;
	return $text;
}

# One scene step, in the words the editor and runner give it. Runtime
# placeholders name what the run supplies rather than showing braces.
sub _guide_stage_step_text {
	my ($step) = @_;
	return 'an unreadable step' unless ref $step eq 'HASH';
	my $type = lc _guide_stage_clean($step->{'type'} // $step->{'do'} // '');
	$type = 'device' if !length $type && defined $step->{'device'};
	$type = 'unknown' unless length $type;
	if ($type eq 'device' || $type eq 'ir' || $type eq 'pin') {
		my $device = _guide_stage_scalar($step->{'device'} // '');
		my $what = '';
		my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
		my @caps = sort keys %{$set};
		if (@caps) {
			my @bits;
			foreach my $cap (@caps) {
				my $value = _guide_stage_scalar($set->{$cap});
				push @bits, _guide_stage_clean($cap) . (length $value ? ' to ' . $value : '');
			}
			$what = join(', ', @bits);
		}
		elsif (defined $step->{'capability'} && length _guide_stage_clean($step->{'capability'})) {
			$what = _guide_stage_clean($step->{'capability'})
				. (length($step->{'value'} // '') ? ' to ' . _guide_stage_scalar($step->{'value'}) : '');
		}
		my $text = 'set ' . (length $device ? "'" . _guide_stage_pretty($device) . "'" : 'a device');
		$text .= ' ' . $what if length $what;
		return $text;
	}
	if ($type eq 'music') {
		my $query = _guide_stage_scalar($step->{'query'} // '');
		my $machine = _guide_stage_scalar($step->{'machine'} // '');
		$query = 'the named music' if $query eq '{music_query}' || !length $query;
		$query =~ s/\{music_query\}/the named music/g;
		my $text = 'play ' . $query;
		$machine = 'the named machine' if $machine eq '{machine}';
		$machine =~ s/\{machine\}/the named machine/g;
		$text .= ' on ' . $machine if length $machine;
		return $text;
	}
	if ($type eq 'mixer') {
		my $target = _guide_stage_clean($step->{'target'} // $step->{'scope'} // '');
		$target = 'patch_route' if $target eq 'route';
		my $who = _guide_stage_scalar($step->{'name'} // $step->{'index'} // $step->{'route'} // $step->{'source'} // '');
		my $param = _guide_stage_clean($step->{'param'} // $step->{'control'} // '');
		my $value = _guide_stage_scalar($step->{'value'} // '');
		my $text = 'set the mixer';
		$text .= ' ' . $target if length $target;
		$text .= ' ' . $who if length $who;
		$text .= ' ' . $param if length $param;
		$text .= ' to ' . $value if length $value;
		return $text;
	}
	if ($type eq 'mode' || $type eq 'volume') {
		return 'apply the resolved ' . $type;
	}
	if ($type eq 'delay') {
		my $ms = _guide_stage_num($step->{'ms'} // $step->{'delay_ms'});
		return 'wait' . (defined $ms ? ' ' . int($ms) . ' milliseconds' : ' a moment');
	}
	if ($type eq 'noop') {
		return 'do nothing';
	}
	return "an unsupported step type '" . _guide_stage_clean($type) . "'";
}

sub _guide_stage_scene_line {
	my ($scene) = @_;
	my $name = "'" . _guide_stage_pretty($scene->{'name'} // '') . "'";
	my $line = $name;
	my $room = _guide_stage_pretty($scene->{'room'} // '');
	$line .= ' in the ' . $room if length $room;
	my $mode = _guide_stage_clean($scene->{'mode'} // '');
	$line .= ' (' . $mode . ' mode)' if length $mode;
	return $line;
}

sub _guide_stage_scene_text {
	my ($scene) = @_;
	my $parts = _guide_stage_scene_line($scene);
	my $kind = _guide_stage_clean($scene->{'kind'} // '');
	$parts .= ', kind ' . $kind if length $kind;
	my $modes = ref $scene->{'modes'} eq 'ARRAY'
		? [ map { _guide_stage_clean($_) } grep { defined $_ && !ref $_ && length _guide_stage_clean($_) } @{$scene->{'modes'}} ]
		: [];
	$parts .= '; content modes: ' . join(', ', @{$modes}) if @{$modes};
	my $params = ref $scene->{'params'} eq 'ARRAY'
		? [ map { _guide_stage_clean($_) } grep { defined $_ && !ref $_ && length _guide_stage_clean($_) } @{$scene->{'params'}} ]
		: [];
	$parts .= '; parameters: ' . join(', ', @{$params}) if @{$params};
	my $steps = ref $scene->{'steps'} eq 'ARRAY' ? $scene->{'steps'} : [];
	if (@{$steps}) {
		my @spoken;
		my $n = 0;
		foreach my $step (@{$steps}) {
			$n++;
			push @spoken, $n . '. ' . _guide_stage_step_text($step);
		}
		$parts .= '; steps: ' . join('; ', @spoken);
	}
	else {
		$parts .= '; no steps - running it sets the ' . _guide_stage_clean($scene->{'mode'} // 'movie') . ' mode only';
	}
	return $parts;
}

sub _guide_stage_device_line {
	my ($device) = @_;
	my $line = "'" . _guide_stage_pretty($device->{'name'} // '') . "'";
	my $room = _guide_stage_pretty($device->{'room'} // '');
	$line .= ' in the ' . $room if length $room;
	my @bits;
	my $kind = _guide_stage_clean($device->{'kind'} // '');
	push @bits, $kind if length $kind;
	my $driver = _guide_stage_clean($device->{'driver'} // '');
	push @bits, $driver . ' driver' if length $driver;
	$line .= ' (' . join(', ', @bits) . ')' if @bits;
	my $caps = ref $device->{'capabilities'} eq 'ARRAY'
		? [ map { _guide_stage_clean($_) } grep { defined $_ && !ref $_ && length _guide_stage_clean($_) } @{$device->{'capabilities'}} ]
		: [];
	$line .= '; capabilities: ' . join(', ', @{$caps}) if @{$caps};
	return $line;
}

sub _guide_stage_device_text {
	my ($device) = @_;
	my $text = _guide_stage_device_line($device);
	# Only the stored state the registry itself records, under the keys
	# the panel's drivers report - never a live read, never a credential
	# reference, remotes map or driver field.
	my $state = ref $device->{'state'} eq 'HASH' ? $device->{'state'} : {};
	my @bits;
	foreach my $key (qw(power input volume mode mute formatted_state)) {
		my $value = _guide_stage_scalar($state->{$key} // '');
		push @bits, $key . ' ' . $value if length $value;
	}
	$text .= '; stored state: ' . join(', ', @bits) if @bits;
	return $text;
}

sub _guide_stage_show_line {
	my ($show) = @_;
	my $line = "'" . _guide_stage_pretty($show->{'name'} // '') . "'";
	my $room = _guide_stage_pretty($show->{'room'} // '');
	$line .= ' in the ' . $room if length $room;
	my $cues = ref $show->{'cues'} eq 'ARRAY' ? $show->{'cues'} : [];
	$line .= ' (' . scalar(@{$cues}) . ' cue' . (@{$cues} == 1 ? '' : 's') . ')';
	return $line;
}

sub _guide_stage_follow_text {
	my ($follow) = @_;
	return '' unless ref $follow eq 'HASH';
	my $at = _guide_stage_num($follow->{'at'} // $follow->{'seconds'});
	return 'follows the transport at ' . $at . ' seconds' if defined $at;
	my $bpm = _guide_stage_num($follow->{'bpm'});
	$bpm = 120 unless defined $bpm && $bpm > 0;
	my $beat = _guide_stage_num($follow->{'beat'});
	my $bar = _guide_stage_num($follow->{'bar'});
	return '' unless defined $beat || defined $bar;
	my $bpb = _guide_stage_num($follow->{'beats_per_bar'});
	$bpb = 4 unless defined $bpb && $bpb > 0;
	if (defined $bar) {
		my $within = defined $beat ? $beat : 1;
		return 'follows the transport at bar ' . $bar . ', beat ' . $within . ' (' . $bpm . ' bpm)';
	}
	return 'follows the transport at beat ' . $beat . ' (' . $bpm . ' bpm)';
}

sub _guide_stage_show_text {
	my ($show) = @_;
	my $text = _guide_stage_show_line($show);
	my $cues = ref $show->{'cues'} eq 'ARRAY' ? $show->{'cues'} : [];
	unless (@{$cues}) {
		return $text . '; no cues';
	}
	my @spoken;
	my $n = 0;
	foreach my $cue (@{$cues}) {
		$n++;
		next unless ref $cue eq 'HASH';
		my $label = _guide_stage_pretty($cue->{'name'} // '');
		$label = 'cue ' . $n unless length $label;
		my $scene = _guide_stage_pretty($cue->{'scene'} // '');
		$scene = 'no scene' unless length $scene;
		my $say = $n . '. ' . $label . ' -> ' . $scene;
		my $room = _guide_stage_pretty($cue->{'room'} // '');
		$say .= ' in the ' . $room if length $room;
		my $mode = _guide_stage_clean($cue->{'mode'} // '');
		$say .= ' (' . $mode . ')' if length $mode;
		my $follow = _guide_stage_follow_text($cue->{'follow'});
		$say .= '; ' . $follow if length $follow;
		if (defined $cue->{'critical'} && !ref $cue->{'critical'}
			&& "$cue->{'critical'}" =~ /^(?:0|no|off|false)$/i) {
			$say .= '; non-critical';
		}
		push @spoken, $say;
	}
	$text .= @spoken ? '; cues: ' . join('; ', @spoken) : '; no readable cues';
	return $text;
}

sub _guide_stage_last_run_text {
	my ($run) = @_;
	return '' unless ref $run eq 'HASH';
	my $scene = _guide_stage_pretty($run->{'scene'} // '');
	$scene = 'The scene' unless length $scene;
	my $room = _guide_stage_pretty($run->{'room'} // '');
	my $text = $scene;
	$text .= ' in the ' . $room if length $room;
	$text .= $run->{'ok'} ? ' finished' : ' did not finish';
	my $started = _guide_stage_num($run->{'started'});
	$text .= ' at ' . _guide_stage_when($run->{'started'}) if defined $started;
	my $mode = $run->{'mode'};
	$mode = $mode->{'mode'} if ref $mode eq 'HASH';
	$mode = _guide_stage_clean($mode // '');
	$mode = _guide_stage_clean($run->{'resolved'}->{'mode'} // '')
		if !length $mode && ref $run->{'resolved'} eq 'HASH';
	$text .= ' (mode ' . $mode . ')' if length $mode;
	return $text;
}

sub _guide_stage_dropped {
	my ($mode) = @_;
	my %reason = (
		running => 'I have no live "currently running scene" reading: a run is instant and kept as a record, so the newest run is in the last_run answer.',
		currently_running => 'I have no live "currently running scene" reading: a run is instant and kept as a record, so the newest run is in the last_run answer.',
		current => 'I have no live "currently running scene" reading: a run is instant and kept as a record, so the newest run is in the last_run answer.',
		live => 'I have no live Stage reading here: the panel shows live device and mixer state, and I only read the stored record. The newest run is in the last_run answer.',
		now_running => 'I have no live "currently running scene" reading: a run is instant and kept as a record, so the newest run is in the last_run answer.',
		device_state => 'I have no live device-state reading: device state is read back live by the driver when it acts, and the panel shows the stored registry. The stored record for one device is in the device answer.',
		live_state => 'I have no live device-state reading: device state is read back live by the driver when it acts, and the panel shows the stored registry. The stored record for one device is in the device answer.',
		state => 'I have no live device-state reading: device state is read back live by the driver when it acts, and the panel shows the stored registry. The stored record for one device is in the device answer.',
		ir => 'IR emitters, learned codes and sending are live in the Stage Remote pill: I do not learn, send or probe codes here.',
		codes => 'IR emitters, learned codes and sending are live in the Stage Remote pill: I do not learn, send or probe codes here.',
		code => 'IR emitters, learned codes and sending are live in the Stage Remote pill: I do not learn, send or probe codes here.',
		remotes => 'IR emitters, learned codes and sending are live in the Stage Remote pill: I do not learn, send or probe codes here.',
		remote => 'IR emitters, learned codes and sending are live in the Stage Remote pill: I do not learn, send or probe codes here.',
		endpoints => 'IR emitters are discovered live in the Stage Remote pill: I do not probe boards here.',
		emitter => 'IR emitters are discovered live in the Stage Remote pill: I do not probe boards here.',
		learn => 'Learning an IR button is live in the Stage Remote pill: I do not listen for or send codes here.',
		mixer => 'The Mixer pill\'s faders and live engine levels are shown live on the panel: I have no stored mixer reading here. A scene\'s mixer steps are described in its scene answer.',
		lights => 'House lights belong to the House app: a Stage scene that drives lights is described in its scene answer, and I do not switch lights here.',
		climate => 'Climate belongs to the House app: a Stage device\'s stored record is in the device answer, and I do not set climate here.',
		house => 'House lights and climate belong to the House app: I describe stored scenes and devices here and switch nothing.',
		music => 'Playing music is the Music app\'s: a scene\'s music step is described in its scene answer, and I do not play anything here.',
		run => 'Running a scene is a command: say "run scene <name>" and it stages the scene run for confirmation - this read tool never runs one.',
	);
	return $reason{$mode};
}

# Answer one Stage question. $args: mode (status, scenes, scene, devices,
# device, modes, last_run, runs, counts), name, room, q/search, count,
# timestamp. Returns {ok, speech} or {ok => 0, error}. Read-only: nothing
# here runs a scene or actuates a device.
sub guide_stage_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_stage_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview';
	$mode = 'scenes' if $mode eq 'list' || $mode eq 'scene_list' || $mode eq 'names';
	$mode = 'scene' if $mode eq 'one' || $mode eq 'detail' || $mode eq 'read' || $mode eq 'steps';
	$mode = 'devices' if $mode eq 'device_list' || $mode eq 'registry';
	$mode = 'device' if $mode eq 'one_device';
	$mode = 'modes' if $mode eq 'mode' || $mode eq 'mode_list' || $mode eq 'catalogue' || $mode eq 'catalog';
	$mode = 'last_run' if $mode eq 'last' || $mode eq 'latest' || $mode eq 'recent' || $mode eq 'previous_run' || $mode eq 'latest_run' || $mode eq 'recent_run';
	$mode = 'runs' if $mode eq 'run_list' || $mode eq 'history' || $mode eq 'recent_runs';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'shows' if $mode eq 'show_list' || $mode eq 'cue_lists';
	$mode = 'show' if $mode eq 'one_show' || $mode eq 'cue_list';

	my $dropped = _guide_stage_dropped($mode);
	return { ok => 0, error => $dropped } if defined $dropped;

	my %known = map { $_ => 1 } qw(status scenes scene devices device modes shows show last_run runs counts);
	return { ok => 0, error => 'I could not read that Stage question.' } unless $known{$mode};

	my $count = _guide_stage_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $want = _guide_stage_clean($args->{'name'} // $args->{'q'} // $args->{'search'} // '');
	my $room = _guide_stage_clean($args->{'room'} // '');

	if ($mode eq 'scene') {
		return { ok => 0, error => 'Name a scene to read.' } unless length $want && length _guide_stage_key($want);
		my $scenes = _guide_stage_scenes();
		my ($pick, $how) = _guide_stage_find_named($scenes, $want, $room, 'scene');
		return { ok => 0, error => 'That name matches more than one scene, so I will not guess which one you mean.' } if ($how // '') eq 'ambiguous';
		return { ok => 1, speech => 'No scene matches ' . $want . '.' } unless $pick;
		return { ok => 1, speech => 'Scene ' . _guide_stage_scene_text($pick) . '.' };
	}

	if ($mode eq 'show') {
		return { ok => 0, error => 'Name a show to read.' } unless length $want && length _guide_stage_key($want);
		my $shows = _guide_stage_shows();
		my ($pick, $how) = _guide_stage_find_named($shows, $want, $room, 'show');
		return { ok => 0, error => 'That name matches more than one show, so I will not guess which one you mean.' } if ($how // '') eq 'ambiguous';
		return { ok => 1, speech => 'No show matches ' . $want . '.' } unless $pick;
		return { ok => 1, speech => 'Show ' . _guide_stage_show_text($pick) . '.' };
	}

	if ($mode eq 'shows') {
		my $shows = _guide_stage_shows();
		my @pool = @{$shows};
		if (length $room) {
			my $room_key = _guide_stage_key($room);
			@pool = grep { _guide_stage_room_matches(_guide_stage_key($_->{'room'} // ''), $room_key) } @pool;
		}
		if (length $want) {
			my $needle = _guide_stage_key($want);
			@pool = grep {
				my $s = $_;
				my @names = map { _guide_stage_key($_->{'scene'} // '') . ' ' . _guide_stage_key($_->{'name'} // '') }
					grep { ref $_ eq 'HASH' } @{ ref $s->{'cues'} eq 'ARRAY' ? $s->{'cues'} : [] };
				my $hay = join ' ', _guide_stage_key($s->{'name'} // ''), _guide_stage_key($s->{'room'} // ''), @names;
				index($hay, $needle) >= 0;
			} @pool;
		}
		return { ok => 1, speech => 'No show matches ' . $want . '.' } if length $want && !@pool;
		return { ok => 1, speech => 'No Stage shows are stored.' } unless @pool;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Stage shows (' . scalar(@pool) . '): ' . join('; ', map { _guide_stage_show_line($_) } @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'device') {
		return { ok => 0, error => 'Name a device to read.' } unless length $want && length _guide_stage_key($want);
		my $devices = _guide_stage_devices();
		my ($pick, $how) = _guide_stage_find_named($devices, $want, $room, 'device');
		return { ok => 0, error => 'That name matches more than one device, so I will not guess which one you mean.' } if ($how // '') eq 'ambiguous';
		return { ok => 1, speech => 'No Stage device matches ' . $want . '.' } unless $pick;
		return { ok => 1, speech => 'Device ' . _guide_stage_device_text($pick) . '.' };
	}

	if ($mode eq 'counts') {
		my $scenes = _guide_stage_scenes();
		my $devices = _guide_stage_devices();
		my $modes = _guide_stage_modes();
		my $shows = _guide_stage_shows();
		my $runs = _guide_stage_runs();
		my $speech = scalar(@{$scenes}) . ' scene' . (@{$scenes} == 1 ? '' : 's')
			. ', ' . scalar(@{$devices}) . ' device' . (@{$devices} == 1 ? '' : 's')
			. ', ' . scalar(@{$modes}) . ' mode' . (@{$modes} == 1 ? '' : 's')
			. ', ' . scalar(@{$shows}) . ' show' . (@{$shows} == 1 ? '' : 's')
			. ' and ' . scalar(@{$runs}) . ' run' . (@{$runs} == 1 ? '' : 's')
			. ' on this machine.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'scenes') {
		my $scenes = _guide_stage_scenes();
		my @pool = @{$scenes};
		if (length $room) {
			my $room_key = _guide_stage_key($room);
			@pool = grep { _guide_stage_room_matches(_guide_stage_key($_->{'room'} // ''), $room_key) } @pool;
		}
		if (length $want) {
			my $needle = _guide_stage_key($want);
			@pool = grep {
				my $s = $_;
				my $hay = join ' ', _guide_stage_key($s->{'name'} // ''), _guide_stage_key($s->{'room'} // ''),
					_guide_stage_key($s->{'mode'} // ''), _guide_stage_key($s->{'kind'} // '');
				index($hay, $needle) >= 0;
			} @pool;
		}
		return { ok => 1, speech => 'No scene matches ' . $want . '.' } if length $want && !@pool;
		return { ok => 1, speech => 'No scenes are stored.' } unless @pool;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Stage scenes (' . scalar(@pool) . '): ' . join('; ', map { _guide_stage_scene_line($_) } @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'devices') {
		my $devices = _guide_stage_devices();
		my @pool = @{$devices};
		if (length $room) {
			my $room_key = _guide_stage_key($room);
			@pool = grep { _guide_stage_room_matches(_guide_stage_key($_->{'room'} // ''), $room_key) } @pool;
		}
		if (length $want) {
			my $needle = _guide_stage_key($want);
			@pool = grep {
				my $d = $_;
				my $hay = join ' ', _guide_stage_key($d->{'name'} // ''), _guide_stage_key($d->{'room'} // ''),
					_guide_stage_key($d->{'kind'} // ''), _guide_stage_key($d->{'driver'} // '');
				index($hay, $needle) >= 0;
			} @pool;
		}
		return { ok => 1, speech => 'No Stage device matches ' . $want . '.' } if length $want && !@pool;
		return { ok => 1, speech => 'No devices yet: the Stage device registry is empty.' } unless @pool;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Stage devices (' . scalar(@pool) . '): ' . join('; ', map { _guide_stage_device_line($_) } @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'modes') {
		my $modes = _guide_stage_modes();
		return { ok => 1, speech => 'No Stage modes are stored.' } unless @{$modes};
		my @shown = @{$modes}[0 .. (@{$modes} < $count ? $#{$modes} : $count - 1)];
		my $speech = 'Stage modes (' . scalar(@{$modes}) . '): ' . join('; ', map {
			my $text = _guide_stage_pretty($_->{'name'} // '');
			my $layer = _guide_stage_clean($_->{'layer'} // '');
			$text .= ' (' . $layer . ')' if length $layer;
			$text;
		} @shown);
		$speech .= '; and ' . (@{$modes} - $count) . ' more' if @{$modes} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'last_run') {
		my $runs = _guide_stage_runs();
		my $text = @{$runs} ? _guide_stage_last_run_text($runs->[0]) : '';
		return { ok => 1, speech => 'No scene has run on this machine yet.' } unless length $text;
		return { ok => 1, speech => 'Last run: ' . $text . '.' };
	}

	if ($mode eq 'runs') {
		my $runs = _guide_stage_runs();
		return { ok => 1, speech => 'No scene has run on this machine yet.' } unless @{$runs};
		my @shown = @{$runs}[0 .. (@{$runs} < $count ? $#{$runs} : $count - 1)];
		my $speech = 'Recent Stage runs (' . scalar(@{$runs}) . '): ' . join('; ', map { _guide_stage_last_run_text($_) } @shown);
		$speech .= '; and ' . (@{$runs} - $count) . ' more' if @{$runs} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# status: the stored record summed - scenes, devices, modes, and the
	# newest run the panel's note names. Live state stays the panel's.
	my $scenes = _guide_stage_scenes();
	my $devices = _guide_stage_devices();
	my $modes = _guide_stage_modes();
	my $shows = _guide_stage_shows();
	my $runs = _guide_stage_runs();
	my @parts;
	if (@{$scenes}) {
		my @names = map { _guide_stage_scene_line($_) } @{$scenes}[0 .. (@{$scenes} < 3 ? $#{$scenes} : 2)];
		my $text = scalar(@{$scenes}) . ' scene' . (@{$scenes} == 1 ? '' : 's') . ': ' . join('; ', @names);
		$text .= '; and ' . (@{$scenes} - 3) . ' more' if @{$scenes} > 3;
		push @parts, $text;
	}
	else {
		push @parts, 'no scenes stored';
	}
	push @parts, scalar(@{$devices}) . ' device' . (@{$devices} == 1 ? '' : 's');
	push @parts, scalar(@{$modes}) . ' mode' . (@{$modes} == 1 ? '' : 's');
	push @parts, scalar(@{$shows}) . ' show' . (@{$shows} == 1 ? '' : 's');
	my $last_text = @{$runs} ? _guide_stage_last_run_text($runs->[0]) : '';
	if (length $last_text) {
		push @parts, 'last run: ' . $last_text;
	}
	else {
		push @parts, 'no scene has run on this machine yet';
	}
	push @parts, 'stored record only, not a live reading';
	return { ok => 1, speech => 'Stage: ' . join('; ', @parts) . '.' };
}

1;
