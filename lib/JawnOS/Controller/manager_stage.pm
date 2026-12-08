package Manager;

# manager_stage: the first Stage slice - a read-only page and a scene run that
# resolves a mode and relays a named play. Stage itself owns scenes, shows and
# the run record; a step writes through the owning app's route (docs/stage-roadmap
# §10.4), never a table or an engine socket directly. This slice has no scene
# store yet: it names the sample scenes in the page and runs the one a caller
# passes, so the mode resolver and the named-play path are mounted before the
# console exists.
#
# The page answers as a window JSON, like Sound: the start menu's own opener asks
# for it. The run answers JSON because the Guide and the app-action bridge read it
# as one result.
use strict;
use warnings;
use utf8;

# GET /manager/stage
sub action_53100 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');

	# The sample scenes are what the first slice can show: a room mode and the
	# room they belong to. They are data, not code, and the run route accepts any
	# scene name until the scene store lands.
	my @scenes = (
		{ name => 'watch_movie',        room => 'living room', mode => 'movie' },
		{ name => 'music_in_the_kitchen', room => 'kitchen',   mode => 'music' },
		{ name => 'party',              room => 'living room', mode => 'party' },
	);

	my $contents = $c->render_to_string(
		template => 'apps/stage',
		scenes   => \@scenes,
		note     => &subs::ui('No scene has run from this page yet.'),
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
# `mode` is the scene's room mode and `requested` the content overlay a person
# asks for (action, dialogue). The resolver applies the house level and the
# context, then this route either returns a no-op step list or relays the scene's
# `music_query` to the named machine through the same `play_music` path the
# Guide and a program step use. The peer searches its own library; this machine
# never does.
sub action_53101 {
	my $c = shift;

	my $scene        = &stage_param($c, 'scene');
	my $room         = &stage_param($c, 'room');
	my $mode         = &stage_param($c, 'mode');
	my $requested    = &stage_param($c, 'requested');
	my $music_query  = &stage_param($c, 'music_query');
	my $machine      = &stage_param($c, 'machine');
	my $force        = &stage_param($c, 'force');
	my $late_night   = &stage_truthy($c->param('late_night'));

	my $house_level = eval { &subs::sound_house_level() };
	$house_level = 'sound' unless defined $house_level && length $house_level;

	require JawnOS::Stage::Mode;
	my $resolution = JawnOS::Stage::Mode::stage_mode_resolve({
		scene_mode  => (length $mode ? $mode : 'movie'),
		requested   => (length $requested ? $requested : undef),
		house_level => $house_level,
		context     => { late_night => $late_night },
	});

	my $result = {
		ok    => ($resolution->{'ok'} ? 1 : 0),
		scene => $scene,
		room  => $room,
		mode  => $resolution,
		steps => [],
	};
	$result->{'force'} = $force if defined $force && length $force;
	$result->{'error'} = $resolution->{'error'}
		if !$resolution->{'ok'} && defined $resolution->{'error'} && length $resolution->{'error'};

	if (length $music_query) {
		my $reply = eval {
			&Manager::remote_command_execute($c, {
				action  => 'play_music',
				query   => $music_query,
				machine => $machine,
			}, { structured => 1 });
		};
		my ($music_ok, $speech);
		if (ref $reply eq 'HASH') {
			$music_ok = $reply->{'ok'} ? 1 : 0;
			$speech   = $reply->{'speech'} // $reply->{'error'} // '';
		}
		else {
			$music_ok = (defined $reply && length $reply) ? 1 : 0;
			$speech   = defined $reply ? "$reply" : '';
		}
		$speech = "$speech" unless ref $speech;
		$result->{'music'} = { ok => $music_ok, speech => $speech };
		$result->{'ok'} = 0 unless $music_ok;
	}

	$c->render(json => $result);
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
