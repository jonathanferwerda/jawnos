package Manager;

# manager_stage: the Stage app's first store-backed page and real scene runner.
# Stage owns scenes, modes and runs; the store is `JawnOS::Stage::Store` and the
# runner is `JawnOS::Stage::Runner`. A step writes through the owning app's route
# (docs/stage-roadmap §10.4), never a table or an engine socket directly.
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
	my $scenes = JawnOS::Stage::Store::stage_scene_list();
	my $runs = JawnOS::Stage::Store::stage_run_list();
	my $last = ref $runs eq 'ARRAY' ? $runs->[0] : undef;

	my $contents = $c->render_to_string(
		template  => 'apps/stage',
		scenes    => $scenes,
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

	require JawnOS::Stage::Runner;
	my $result = JawnOS::Stage::Runner::stage_run_scene($c, $scene, $opts);
	$c->render(json => $result);
}

# GET /manager/stage/scenes
#
# The stored catalogue and the newest runs, for the page and for a test that
# does not want to drive the whole window. Definitions are house-wide; the runs
# are this machine's.
sub action_53102 {
	my $c = shift;
	require JawnOS::Stage::Store;
	my $scenes = JawnOS::Stage::Store::stage_scene_list();
	my $modes = JawnOS::Stage::Store::stage_mode_list();
	my $runs = JawnOS::Stage::Store::stage_run_list();
	$c->render(json => {
		ok     => 1,
		scenes => $scenes,
		modes  => $modes,
		runs   => $runs,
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
