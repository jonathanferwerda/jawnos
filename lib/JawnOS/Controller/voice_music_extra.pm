package Manager;

# voice_music_extra: the small JSON surface voice uses to drive Music. The
# Music player's transport lives in the browser (musicTransportLocal in
# public/js/music.js), so the transport actions name the console command the
# websocket router already knows and send it to the music channel. The state
# read, the queue read and the two setting writes call the same helpers the
# Music window's own routes use, so the spoken answer is the window's answer.
# Every action returns JSON so the app-action bridge can speak the result.
use strict;
use warnings;
no warnings 'uninitialized';

sub action_99710 {
	my $c = shift;
	my $action = lc($c->param('action') // '');
	$action = 'prev' if $action eq 'previous';
	my %known = map { $_ => 1 } qw(play pause next prev stop seek_percent seek_delta);
	unless ($known{$action}) {
		$c->render(json => { ok => 0, error => 'Choose play, pause, next, previous, stop, seek_percent or seek_delta.' });
		return;
	}
	# A time-seek is a position in the current track, not a relative jump. There is
	# no relative seek ("+30 seconds") yet: the browser's seek_percent is the only
	# primitive, so a caller must name the target percentage. The route owns the
	# range check and sends the player the number.
	# A relative seek reads the player's own clock, clamps the target into the
	# track, and sends the browser the absolute time it already accepts
	# (musicTransportLocal's seek_time). The position/duration come from the same
	# player cache the controller shows.
	if ($action eq 'seek_delta') {
		my $raw = $c->param('delta');
		my $delta = (defined $raw && !ref $raw && $raw =~ /^-?\d+(?:\.\d+)?$/)
			? 0 + $raw : undef;
		unless (defined $delta && $delta != 0 && abs($delta) <= 3600) {
			$c->render(json => { ok => 0, error => 'Give a delta in seconds from -3600 to 3600.' });
			return;
		}
		my $state = &music_transport_state();
		my $current = (ref $state eq 'HASH' && defined $state->{'currentTime'}
			&& $state->{'currentTime'} =~ /^-?\d+(?:\.\d+)?$/)
			? 0 + $state->{'currentTime'} : 0;
		my $duration = (ref $state eq 'HASH' && defined $state->{'duration'}
			&& $state->{'duration'} =~ /^\d+(?:\.\d+)?$/)
			? 0 + $state->{'duration'} : 0;
		unless ($duration > 0) {
			$c->render(json => { ok => 0, error => 'The track length is not known yet, so I cannot move within it.' });
			return;
		}
		my $target = $current + $delta;
		$target = 0 if $target < 0;
		$target = $duration if $target > $duration;
		my $ok = &music_transport_local('seek_time', { time => $target });
		my %json = (ok => ($ok ? 1 : 0), action => 'seek_delta', delta => $delta, target => $target);
		$json{'error'} = 'The player did not accept that.' unless $ok;
		$c->render(json => \%json);
		return;
	}
	if ($action eq 'seek_percent') {
		my $raw = $c->param('percent');
		my $percent = (defined $raw && !ref $raw && $raw =~ /^-?\d+(?:\.\d+)?$/)
			? 0 + $raw : undef;
		unless (defined $percent && $percent >= 0 && $percent <= 100) {
			$c->render(json => { ok => 0, error => 'Give a percent from 0 to 100.' });
			return;
		}
		my $ok = &music_transport_local('seek_percent', { percent => $percent });
		my %json = (ok => ($ok ? 1 : 0), action => 'seek_percent', percent => $percent);
		$json{'error'} = 'The player did not accept that.' unless $ok;
		$c->render(json => \%json);
		return;
	}
	&Websocket::send('server', { console => &Websocket::console_command('musicTransportLocal', $action) });
	$c->render(json => { ok => 1, action => $action });
}

# What the player is doing (GET /manager/music/transport_state).
sub action_99740 {
	my $c = shift;
	$c->render(json => &music_transport_state());
}

# The current queue, around the playing row (GET /manager/music/remote_queue).
sub action_99741 {
	my $c = shift;
	$c->render(json => &music_remote_queue());
}

# One playback setting (POST /manager/music/remote_setting): subtitle mode,
# volume normalization, video or equalizer. The whitelist is the helper's.
sub action_99742 {
	my $c = shift;
	my $setting = $c->param('setting') || '';
	my $value = $c->param('value');
	my %known = map { $_ => 1 } qw(normalize video equalizer subtitles library crossfade);
	unless ($known{$setting}) {
		$c->render(json => { ok => 0, error => 'That setting cannot be changed there.' });
		return;
	}
	my $ok = &music_remote_setting_write($setting, $value);
	$c->render(json => { ok => ($ok ? 1 : 0), setting => $setting });
}

# The output the player sends its sound to (POST /manager/music/remote_output).
sub action_99743 {
	my $c = shift;
	my $output = $c->param('output') || '';
	my $ok = &music_output_pick($output);
	$c->render(json => { ok => ($ok ? 1 : 0), output => $output });
}

# The player's big picture (POST /manager/music/fullscreen): value 1 fills the
# screen and 0 brings the picture back to its window.
sub action_99744 {
	my $c = shift;
	my $value = $c->param('value');
	$value = '1' unless defined $value && length $value;
	my $ok = &music_transport_local('fullscreen', { value => $value });
	$c->render(json => { ok => ($ok ? 1 : 0), action => 'fullscreen', value => $value });
}

# The speakers and rooms the player can send its sound to
# (GET /manager/music/remote_outputs). This is the list the Music window's
# Output picker draws; the spoken resolver matches a room's name against it
# before it proposes one.
sub action_99745 {
	my $c = shift;
	$c->render(json => &music_output_catalogue($c->param('source_signatorial') || ''));
}

# The audio-effects rack and its palette (GET /manager/music/remote_effects).
# The Guide reads this before it adds or changes an effect.
sub action_99746 {
	my $c = shift;
	$c->render(json => &music_audio_fx_read());
}

# Add an effect, set one of its controls, bypass/un-bypass it, or remove it
# (POST /manager/music/remote_effect). The write is the `music` app's
# `audio_fx` setting, applied to the open Music window through the same
# musicSettingApply instruction the remote-setting route uses.
sub action_99747 {
	my $c = shift;
	$c->render(json => &music_audio_fx_apply({
		mode => $c->param('mode') // $c->param('do'),
		name => $c->param('name') // $c->param('effect'),
		index => $c->param('index'),
		control => $c->param('control'),
		value => $c->param('value'),
		bypass => $c->param('bypass')
	}));
}

1;
