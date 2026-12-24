package Manager;

# manager_stage: the Stage app's first store-backed page and real scene runner.
# Stage owns scenes, modes, runs and the first device registry; the stores are
# `JawnOS::Stage::Store` and `JawnOS::Stage::Devices`, the runner is
# `JawnOS::Stage::Runner`, the driver contract is `JawnOS::Stage::Driver` and the
# scene name index is `JawnOS::Stage::Alias`. A step writes through the owning
# app's route (docs/stage-roadmap 10.4), never a table or an engine socket
# directly.
#
# The page answers as a window JSON, like Sound: the start menu's own opener asks
# for it. The run and the store reads answer JSON because the Guide, the
# app-action bridge and the page read one result.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json);

# GET /manager/stage
sub action_53100 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');

	require JawnOS::Stage::Store;
	require JawnOS::Stage::Devices;
	my $scenes = JawnOS::Stage::Store::stage_scene_list();
	my $devices = JawnOS::Stage::Devices::stage_device_list();
	my $runs = JawnOS::Stage::Store::stage_run_list();
	my $last = ref $runs eq 'ARRAY' ? $runs->[0] : undef;

	my $contents = $c->render_to_string(
		template  => 'apps/stage',
		scenes    => $scenes,
		devices   => $devices,
		last_run  => $last,
		note      => &stage_last_run_note($last),
	);
	my $window = &window_maker({
		user_agent => $c->param('user_agent'),
		app        => 'stage',
		contents   => $contents,
	}, $timestamp);
	$c->render(json => { window => $window });
}

# POST /manager/stage/run
#
# The runner loads the named scene (and room, when given), merges the runtime
# parameters, resolves the mode and executes the scene's steps. The controller
# stays thin so the same runner serves the page, the Guide and a future console.
sub action_53101 {
	my $c = shift;

	my $scene = &stage_param($c, 'scene');
	my $opts = {
		room        => &stage_param($c, 'room'),
		mode        => &stage_param($c, 'mode'),
		requested   => &stage_param($c, 'requested'),
		music_query => &stage_param($c, 'music_query'),
		machine     => &stage_param($c, 'machine'),
		force       => &stage_param($c, 'force'),
		late_night  => &stage_truthy($c->param('late_night')),
	};

	# A person and the Guide name a scene the way it is said, not the way it is
	# stored. Resolve the alias before the runner so "watch TV" and "the
	# kitchen" reach the stored scene; no match keeps the original name and lets
	# the runner report a missing scene.
	require JawnOS::Stage::Alias;
	my $match = defined $scene && length $scene && !ref $scene
		? JawnOS::Stage::Alias::stage_scene_resolve($scene, $opts->{'room'})
		: undef;

	require JawnOS::Stage::Runner;
	my $result = $match
		? JawnOS::Stage::Runner::stage_run_scene($c, $match->{'scene'}, $opts)
		: JawnOS::Stage::Runner::stage_run_scene($c, $scene, $opts);
	if ($match && $match->{'reason'} ne 'exact') {
		$result->{'alias'} = {
			reason => $match->{'reason'},
			name   => $match->{'name'},
			room   => $match->{'room'},
		};
	}
	$c->render(json => $result);
}

# GET /manager/stage/scenes
#
# The stored catalogue and the newest runs, for the page and for a test that
# does not want to drive the whole window. Definitions are house-wide; the runs
# are this machine's. The alias index is exposed so a caller can see how a name
# reaches a scene without guessing.
sub action_53102 {
	my $c = shift;
	require JawnOS::Stage::Store;
	require JawnOS::Stage::Alias;
	my $scenes = JawnOS::Stage::Store::stage_scene_list();
	my $modes = JawnOS::Stage::Store::stage_mode_list();
	my $runs = JawnOS::Stage::Store::stage_run_list();
	my $aliases = JawnOS::Stage::Alias::stage_scene_alias_list();
	$c->render(json => {
		ok      => 1,
		scenes  => $scenes,
		modes   => $modes,
		runs    => $runs,
		aliases => $aliases,
	});
}

# POST /manager/stage/scene
#
# Save one scene as a JSON object in the `scene` field. This is the small writer
# the first page needs; the runner is the only other writer, and it writes runs.
sub action_53103 {
	my $c = shift;
	my $raw = $c->param('scene');
	my $scene = defined $raw && !ref $raw ? eval { decode_json($raw) } : undef;
	if (ref $scene ne 'HASH') {
		$c->render(json => { ok => 0, error => 'the scene must be a JSON object' });
		return;
	}
	require JawnOS::Stage::Store;
	$c->render(json => JawnOS::Stage::Store::stage_scene_save($scene));
}

# GET /manager/stage/devices
#
# The stored device registry. An empty registry is a valid answer; the page
# says so rather than seeding fake hardware.
sub action_53104 {
	my $c = shift;
	require JawnOS::Stage::Devices;
	my $devices = JawnOS::Stage::Devices::stage_device_list();
	$c->render(json => {
		ok      => 1,
		devices => $devices,
		count   => scalar @{ $devices },
	});
}

# POST /manager/stage/device
#
# Save one device as a JSON object in the `device` field. The registry validates
# and normalizes it; a partial save keeps the fields it does not name.
sub action_53105 {
	my $c = shift;
	my $raw = $c->param('device');
	my $device = defined $raw && !ref $raw ? eval { decode_json($raw) } : undef;
	if (ref $device ne 'HASH') {
		$c->render(json => { ok => 0, error => 'the device must be a JSON object' });
		return;
	}
	require JawnOS::Stage::Devices;
	$c->render(json => JawnOS::Stage::Devices::stage_device_save($device));
}

# POST /manager/stage/device/command
#
# One capability write through the device's driver, for Setup and the console.
# The request names the device (and optional room), one capability and its
# value; the driver result is returned unchanged, including the IR driver's
# honest `assumed`.
sub action_53106 {
	my $c = shift;
	my $device = &stage_param($c, 'device');
	my $capability = &stage_param($c, 'capability');
	if (!length $device) {
		$c->render(json => { ok => 0, error => 'the command names no device' });
		return;
	}
	if (!length $capability) {
		$c->render(json => { ok => 0, error => 'the command names no capability' });
		return;
	}

	my $step = {
		type   => 'device',
		device => $device,
		set    => { $capability => $c->param('value') },
	};
	require JawnOS::Stage::Driver;
	$c->render(json => JawnOS::Stage::Driver::stage_apply_step(
		$c, $step, { room => &stage_param($c, 'room') },
	));
}

# POST /manager/stage/delete
#
# Delete one stored scene, mode or device. `kind` names the collection and
# `name` (or `uuid`) the record; a room narrows a scene or device of the same
# name. The store writes a durable `single` tombstone before it removes the row,
# so a peer cannot hand it back. A second delete is idempotent (`deleted => 0`);
# a compiled mode with no stored row is refused rather than hidden.
sub action_53107 {
	my $c = shift;
	my $kind = lc &stage_param($c, 'kind');
	my $name = &stage_param($c, 'name');
	my $uuid = &stage_param($c, 'uuid');
	my $room = &stage_param($c, 'room');
	if (!length $name && !length $uuid) {
		$c->render(json => { ok => 0, error => 'the delete names no record' });
		return;
	}

	my $spec = { name => $name, uuid => $uuid, room => $room };
	if ($kind eq 'scene') {
		require JawnOS::Stage::Store;
		$c->render(json => JawnOS::Stage::Store::stage_scene_delete($spec));
	}
	elsif ($kind eq 'mode') {
		require JawnOS::Stage::Store;
		$c->render(json => JawnOS::Stage::Store::stage_mode_delete($spec));
	}
	elsif ($kind eq 'device') {
		require JawnOS::Stage::Devices;
		$c->render(json => JawnOS::Stage::Devices::stage_device_delete($spec));
	}
	elsif ($kind eq 'run') {
		require JawnOS::Stage::Store;
		$c->render(json => JawnOS::Stage::Store::stage_run_delete($spec));
	}
	elsif ($kind eq 'room') {
		require JawnOS::Stage::Store;
		$c->render(json => JawnOS::Stage::Store::stage_room_delete($spec));
	}
	elsif ($kind eq 'show') {
		require JawnOS::Stage::Store;
		$c->render(json => JawnOS::Stage::Store::stage_show_delete($spec));
	}
	else {
		$c->render(json => {
			ok    => 0,
			error => "unknown kind '$kind' (scene, mode, device, run, room or show)",
		});
	}
}

# GET /manager/stage/ir
#
# The IR endpoints the Remote pill can learn from and blast through, with the
# remotes each one already holds. Discovery lives in JawnOS::Stage::Remote: a
# Pico answers from its own operator door / board pins report, the T-Watch S3
# from its Stage device record (address and port included).
sub action_53108 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => {
		ok        => 1,
		endpoints => JawnOS::Stage::Remote::stage_ir_endpoints(),
	});
}

# POST /manager/stage/ir/learn
#
# Start a learn window on a Pico receiver. The board captures the burst and
# POSTs it to /watch/ir, which stores it as a pending remote on the endpoint.
sub action_53109 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => JawnOS::Stage::Remote::stage_ir_learn({
		endpoint => &stage_param($c, 'endpoint'),
		pin      => &stage_param($c, 'pin'),
		ms       => &stage_param($c, 'ms'),
	}));
}

# POST /manager/stage/ir/save
#
# Name a capture. A pending Pico capture is already stored by /watch/ir, so a
# save with the same name (or `from` naming the pending entry) keeps its seq.
# A caller may instead pass `protocol => 'NEC'` with an address and command, and
# the raw sequence is built server-side from the manufacturer's code chart.
sub action_53110 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => JawnOS::Stage::Remote::stage_ir_save({
		endpoint => &stage_param($c, 'endpoint'),
		name     => &stage_param($c, 'name'),
		seq      => $c->param('seq'),
		pin      => &stage_param($c, 'pin'),
		from     => &stage_param($c, 'from'),
		protocol => $c->param('protocol'),
		address  => $c->param('address'),
		command  => $c->param('command'),
		bits     => $c->param('bits'),
		repeats  => $c->param('repeats'),
	}));
}

# POST /manager/stage/ir/send
#
# Replay one named remote through its endpoint. A Pico uses the board's socket
# or WebServer; the watch uses its own HTTP relay, dialled on the endpoint's
# address and port.
sub action_53111 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => JawnOS::Stage::Remote::stage_ir_send({
		endpoint => &stage_param($c, 'endpoint'),
		name     => &stage_param($c, 'name'),
	}));
}

# POST /manager/stage/ir/delete
sub action_53112 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => JawnOS::Stage::Remote::stage_ir_delete({
		endpoint => &stage_param($c, 'endpoint'),
		name     => &stage_param($c, 'name'),
	}));
}

# GET /manager/stage/ir/codes
#
# The code catalogue: all sources, a brand/kind/model search, or one source's
# parsed buttons. The source key is a stored row's uuid or a curated id; the
# page never supplies a URL.
sub action_53113 {
	my $c = shift;
	require JawnOS::Stage::Codes;
	my $source = &stage_param($c, 'source');
	if (length $source) {
		$c->render(json => JawnOS::Stage::Codes::stage_code_source($source));
		return;
	}
	my $search = &stage_param($c, 'search');
	my $kind = &stage_param($c, 'kind');
	if (length $search || length $kind) {
		$c->render(json => {
			ok      => 1,
			sources => JawnOS::Stage::Codes::stage_code_search($search, $kind),
		});
		return;
	}
	$c->render(json => {
		ok      => 1,
		sources => JawnOS::Stage::Codes::stage_code_catalog(),
	});
}

# POST /manager/stage/ir/codes/import
#
# Save chosen library buttons on one blaster as named remotes. `names` is a
# comma-separated list of the source's button names; an empty list means the
# whole source (the page's Add all). The endpoint is the emitter the handset
# sends through, so the imported names are the names the handset presses.
sub action_53114 {
	my $c = shift;
	require JawnOS::Stage::Codes;
	my @names = grep { length } map { s/^\s+|\s+$//gr }
		split /,/, &stage_param($c, 'names');
	$c->render(json => JawnOS::Stage::Codes::stage_code_import({
		endpoint => &stage_param($c, 'endpoint'),
		source   => &stage_param($c, 'source'),
		names    => \@names,
	}));
}

# POST /manager/stage/ir/codes/refresh
#
# Record every model file the public LIRC and IRDB trees carry for one brand.
# The brand is a person's word; the server matches it to a tree directory, so a
# heat pump or an AC brand becomes searchable without a code change.
sub action_53115 {
	my $c = shift;
	require JawnOS::Stage::Codes;
	$c->render(json => JawnOS::Stage::Codes::stage_code_refresh(
		&stage_param($c, 'brand'),
	));
}

# POST /manager/stage/ir/codes/paste
#
# Store a pasted LIRC XML or IRDB CSV file as a source, for a code set the
# public trees do not carry. The same parsers and the same store are used.
sub action_53116 {
	my $c = shift;
	require JawnOS::Stage::Codes;
	$c->render(json => JawnOS::Stage::Codes::stage_code_paste({
		brand  => &stage_param($c, 'brand'),
		kind   => &stage_param($c, 'kind'),
		model  => &stage_param($c, 'model'),
		source => &stage_param($c, 'source'),
		text   => &stage_param($c, 'text'),
	}));
}

# POST /manager/stage/ir/codes/setup
#
# One press sets up a whole remote: import the handset's probable buttons from a
# source onto a blaster and record the capability -> remote map on a named Stage
# device (merging the device's existing map). `names` is a JSON array or a comma
# list and narrows the probable set; an empty `device` imports the codes only.
sub action_53117 {
	my $c = shift;
	require JawnOS::Stage::Codes;

	my @names;
	my $raw = $c->param('names');
	if (defined $raw && !ref $raw && length $raw) {
		if ("$raw" =~ /^\s*\[/) {
			my $decoded = eval { decode_json("$raw") };
			@names = grep { defined $_ && !ref $_ && length } map { s/^\s+|\s+$//gr } @{$decoded}
				if ref $decoded eq 'ARRAY';
		}
		else {
			@names = grep { length } map { s/^\s+|\s+$//gr } split /,/, "$raw";
		}
	}

	$c->render(json => JawnOS::Stage::Codes::stage_code_setup({
		endpoint => &stage_param($c, 'endpoint'),
		source   => &stage_param($c, 'source'),
		device   => &stage_param($c, 'device'),
		names    => \@names,
	}));
}

# POST /manager/stage/ir/probe
#
# Try one candidate from the Remote pill's Learn search. The page steps the
# list; the person stops on the code the device answered and saves it. The
# probe sends without storing anything.
sub action_53118 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => JawnOS::Stage::Remote::stage_ir_probe({
		endpoint => &stage_param($c, 'endpoint'),
		brand    => &stage_param($c, 'brand'),
		kind     => &stage_param($c, 'kind'),
		step     => &stage_param($c, 'step'),
	}));
}

# POST /manager/stage/ir/verify
#
# The Pico side of the emitter check: start a capture on the receiver, send the
# selected remote through the blaster, then compare the capture to the sent
# sequence. The finish phase removes the capture that was compared.
sub action_53119 {
	my $c = shift;
	require JawnOS::Stage::Remote;
	$c->render(json => JawnOS::Stage::Remote::stage_ir_verify({
		phase        => &stage_param($c, 'phase'),
		blaster      => &stage_param($c, 'blaster'),
		receiver     => &stage_param($c, 'receiver'),
		name         => &stage_param($c, 'name'),
		sent         => $c->param('sent'),
		capture      => $c->param('capture'),
		capture_name => &stage_param($c, 'capture_name'),
		pin          => &stage_param($c, 'pin'),
		ms           => &stage_param($c, 'ms'),
	}));
}

# GET /manager/stage/rooms
#
# The stored room records: a house-wide name, its aliases and the default scene
# or audio zone it names. An empty room registry is a valid answer; the alias
# matcher falls back to the scenes' own room words when no room is stored.
sub action_53120 {
	my $c = shift;
	require JawnOS::Stage::Store;
	my $rooms = JawnOS::Stage::Store::stage_room_list();
	$c->render(json => {
		ok    => 1,
		rooms => $rooms,
		count => scalar @{ $rooms },
	});
}

# POST /manager/stage/room
#
# Save one room as a JSON object in the `room` field. The store validates the
# name, aliases and version; a partial save keeps the fields it does not name.
sub action_53121 {
	my $c = shift;
	my $raw = $c->param('room');
	my $room = defined $raw && !ref $raw ? eval { decode_json($raw) } : undef;
	if (ref $room ne 'HASH') {
		$c->render(json => { ok => 0, error => 'the room must be a JSON object' });
		return;
	}
	require JawnOS::Stage::Store;
	$c->render(json => JawnOS::Stage::Store::stage_room_save($room));
}

# GET /manager/stage/shows
#
# The stored show records and their cue lists, house-wide. A show with no cues
# is a valid answer; the page and a test read the same list.
sub action_53122 {
	my $c = shift;
	require JawnOS::Stage::Store;
	my $shows = JawnOS::Stage::Store::stage_show_list();
	$c->render(json => {
		ok    => 1,
		shows => $shows,
		count => scalar @{ $shows },
	});
}

# POST /manager/stage/show
#
# Save one show and its cue list as a JSON object in the `show` field. Cues are
# validated by the store: every cue names a scene, and the known runtime fields
# are normalized; an unknown field is kept.
sub action_53123 {
	my $c = shift;
	my $raw = $c->param('show');
	my $show = defined $raw && !ref $raw ? eval { decode_json($raw) } : undef;
	if (ref $show ne 'HASH') {
		$c->render(json => { ok => 0, error => 'the show must be a JSON object' });
		return;
	}
	require JawnOS::Stage::Store;
	$c->render(json => JawnOS::Stage::Store::stage_show_save($show));
}

# POST /manager/stage/show/go
#
# GO, Back, Jump or Hold one show's cue list. Each cue runs its scene through the
# runner; the cue position is this machine's own setting and survives a reload
# or a restart. A failed critical cue stops the show.
sub action_53124 {
	my $c = shift;
	require JawnOS::Stage::Show;
	$c->render(json => JawnOS::Stage::Show::stage_show_go($c, {
		show    => &stage_param($c, 'show'),
		action  => &stage_param($c, 'action'),
		index   => &stage_param($c, 'index'),
		cue     => &stage_param($c, 'cue'),
		release => $c->param('release'),
		position => &stage_param($c, 'position'),
	}));
}

# POST /manager/stage/show/back
#
# The same show runner's Back action, without asking the caller to spell the
# action: the Guide's show_back capability and the console's Back button reach
# the previous cue through this route.
sub action_53125 {
	my $c = shift;
	require JawnOS::Stage::Show;
	$c->render(json => JawnOS::Stage::Show::stage_show_go($c, {
		show   => &stage_param($c, 'show'),
		action => 'back',
	}));
}

# GET /manager/stage/runs
#
# The cross-machine run view: every synced stage_run row with the machine named
# on it, newest first, optionally narrowed by `machine`. Runs stay written and
# retained per signatorial; this read changes no row.
sub action_53126 {
	my $c = shift;
	require JawnOS::Stage::Store;
	$c->render(json => JawnOS::Stage::Store::stage_run_view({
		machine => &stage_param($c, 'machine'),
		limit   => &stage_param($c, 'limit'),
	}));
}

# GET /manager/stage/state
#
# The console read model: the stored rooms, devices, scenes, modes, shows and
# recent runs across machines, plus the Audio, Video, Lights and cue decks read
# through their owning stores. Nothing here runs a scene, probes hardware or
# writes a row.
sub action_53127 {
	my $c = shift;
	require JawnOS::Stage::Store;
	require JawnOS::Stage::Devices;
	require JawnOS::Stage::Decks;
	$c->render(json => {
		ok      => 1,
		machine => JawnOS::Stage::Store::stage_store_machine(),
		rooms   => JawnOS::Stage::Store::stage_room_list(),
		devices => JawnOS::Stage::Devices::stage_device_list(),
		scenes  => JawnOS::Stage::Store::stage_scene_list(),
		modes   => JawnOS::Stage::Store::stage_mode_list(),
		shows   => JawnOS::Stage::Store::stage_show_list(),
		runs    => JawnOS::Stage::Store::stage_run_view({ limit => 20 }),
		decks   => JawnOS::Stage::Decks::stage_deck_read(),
	});
}

# The page's one sentence about the last run. A run is the stored record the
# runner wrote; with none, the page says so instead of inventing one.
sub stage_last_run_note {
	my ($run) = @_;
	$run = undef unless ref $run eq 'HASH';
	return &subs::ui('No scene has run from this page yet.') unless $run;
	my $scene = length(&subs::format_name($run->{'scene'} // ''))
		? &subs::format_name($run->{'scene'} // '')
		: 'The scene';
	my $room = &subs::format_name($run->{'room'} // '');
	my $say = $scene;
	$say .= ' in the ' . $room if length $room;
	$say .= $run->{'ok'} ? ' finished.' : ' did not finish.';
	return &subs::ui('Last run: ') . $say;
}

# A trimmed request field, with an absent one as the empty string.
sub stage_param {
	my ($c, $name) = @_;
	my $value = $c->param($name);
	return '' unless defined $value && !ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

# The forms a person and the Guide use for a yes.
sub stage_truthy {
	my ($value) = @_;
	return 0 unless defined $value && !ref $value;
	return ($value =~ /^(?:1|yes|on|true)$/i) ? 1 : 0;
}

1;
