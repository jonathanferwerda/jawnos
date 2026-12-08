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

# A spoken position is either seconds ("150") or clock text ("2:30", "1:02:03",
# each with an optional fraction). A malformed time, or a seconds field of 60
# or more, is not a position and never reaches the player.
sub music_seek_time_seconds {
	my $raw = shift;
	return undef unless defined $raw && !ref $raw;
	$raw =~ s/^\s+//;
	$raw =~ s/\s+$//;
	return undef unless length $raw;
	return 0 + $raw if $raw =~ /^\d+(?:\.\d+)?$/;
	if ($raw =~ /^(\d+):(\d{1,2})(?:\.(\d+))?$/) {
		my ($min, $sec, $frac) = ($1, $2, $3);
		return undef if $sec >= 60;
		my $time = $min * 60 + $sec;
		$time += "0.$frac" if defined $frac && length $frac;
		return $time;
	}
	if ($raw =~ /^(\d+):(\d{1,2}):(\d{1,2})(?:\.(\d+))?$/) {
		my ($hour, $min, $sec, $frac) = ($1, $2, $3, $4);
		return undef if $min >= 60 || $sec >= 60;
		my $time = $hour * 3600 + $min * 60 + $sec;
		$time += "0.$frac" if defined $frac && length $frac;
		return $time;
	}
	return undef;
}

sub action_99710 {
	my $c = shift;
	my $action = lc($c->param('action') // '');
	$action = 'prev' if $action eq 'previous';
	my %local_known = map { $_ => 1 } qw(play pause resume next prev stop seek_percent seek_delta seek_time chapter_next chapter_prev);
	my %remote_known = map { $_ => 1 } qw(play pause resume toggle next prev stop volume mute seek_percent seek_time chapter_next chapter_prev);

	# A machine named in the person's words moves the command there. An empty
	# name, "local", or this machine's own name keeps the console command here.
	# A request that arrived relayed is already at its destination.
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	my $named = $c->param('machine');
	$named = $c->param('target') unless defined $named && length $named;
	my ($uuid, $label) = ('', '');
	if (!$remoted && defined $named && !ref $named) {
		$named =~ s/^\s+|\s+$//g;
		if (length $named && $named !~ /^(?:local|me|this|here)$/i) {
			# A resolved uuid is checked against the active rows, exactly as the
			# /music/transport route checks its target.
			$uuid = eval { &Manager::remote_machine_by_words($named) } || '';
			$uuid = $named unless length $uuid;
			my $row = eval { &music_remote_row($uuid) };
			unless ($row && $row->{'uuid'}) {
				$c->render(json => { ok => 0, error => 'I could not find a reachable machine called "' . $named . '".' });
				return;
			}
			$label = $row->{'hostname'} || $row->{'fqdn'} || $named;
			my $me = eval { &subs::signatorial_designer() } || '';
			$uuid = '' if length $me && (($row->{'signatorial'} // '') eq $me);
		}
	}

	if (length $uuid) {
		unless ($remote_known{$action}) {
			my $why = ($action eq 'seek_delta')
				? 'A relative seek only works on this machine; give a percent or a time for ' . $label . '.'
				: 'I cannot send "' . $action . '" to ' . $label . '. Choose play, pause, resume, toggle, next, previous, stop, volume, mute, seek_percent or seek_time.';
			$c->render(json => { ok => 0, error => $why, machine => $label, target => $uuid });
			return;
		}
		# Normalize an argument the peer's transport reads directly. A seek time
		# is seconds there, so "2:30" is parsed exactly as it is on this machine.
		if ($action eq 'seek_time') {
			my $time = &music_seek_time_seconds($c->param('time'));
			unless (defined $time) {
				$c->render(json => { ok => 0, error => 'Give a time in seconds, as minutes:seconds, or as hours:minutes:seconds.', machine => $label, target => $uuid });
				return;
			}
			$c->param('time' => $time);
		}
		elsif ($action eq 'seek_percent') {
			my $raw = $c->param('percent');
			my $percent = (defined $raw && !ref $raw && $raw =~ /^-?\d+(?:\.\d+)?$/)
				? 0 + $raw : undef;
			unless (defined $percent && $percent >= 0 && $percent <= 100) {
				$c->render(json => { ok => 0, error => 'Give a percent from 0 to 100.', machine => $label, target => $uuid });
				return;
			}
			$c->param('percent' => $percent);
		}
		elsif ($action eq 'volume') {
			my $raw = $c->param('value');
			my $level = (defined $raw && !ref $raw && $raw =~ /^-?\d+(?:\.\d+)?$/)
				? 0 + $raw : undef;
			unless (defined $level && $level >= 0 && $level <= 1) {
				$c->render(json => { ok => 0, error => 'Give a volume from 0 to 1.', machine => $label, target => $uuid });
				return;
			}
			$c->param('value' => $level);
		}
		elsif ($action eq 'mute') {
			my $raw = $c->param('value');
			unless (defined $raw && !ref $raw && $raw =~ /^(?:0|1)$/) {
				$c->render(json => { ok => 0, error => 'Say mute for on, or unmute for off.', machine => $label, target => $uuid });
				return;
			}
			$c->param('value' => 0 + $raw);
		}
		# Relay the same action and its arguments through the signed music relay
		# the /music/transport route already uses. That route acts locally when
		# the request arrives marked `remoted`, so nothing is relayed twice.
		$c->param('remote_uuid' => $uuid);
		$c->param('subprocess' => 'yes');
		eval { $c->req->url->path('/music/transport') } if $c->can('req');
		my $reply = &music_remote_relay($c);
		$reply = { ok => 0, error => 'that machine did not answer' } unless ref $reply eq 'HASH';
		$reply->{'action'} = $action unless defined $reply->{'action'};
		$reply->{'machine'} = $label if length $label && !defined $reply->{'machine'};
		$reply->{'target'} = $uuid unless defined $reply->{'target'};
		$c->render(json => $reply);
		return;
	}

	unless ($local_known{$action}) {
		$c->render(json => { ok => 0, error => 'Choose play, pause, resume, next, previous, stop, seek_percent, seek_delta, seek_time, chapter_next or chapter_prev.' });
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
	if ($action eq 'seek_time') {
		my $time = &music_seek_time_seconds($c->param('time'));
		unless (defined $time) {
			$c->render(json => { ok => 0, error => 'Give a time in seconds, as minutes:seconds, or as hours:minutes:seconds.' });
			return;
		}
		my $ok = &music_transport_local('seek_time', { time => $time });
		my %json = (ok => ($ok ? 1 : 0), action => 'seek_time', time => $time);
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

# The player's theatre (POST /manager/music/theatre): value on/off. Theatre is
# this window's own dress, so a window showing another machine has none to
# change and says so rather than acting on the wrong player.
sub action_99748 {
	my $c = shift;
	my $value = $c->param('value');
	$value = 'on' unless defined $value && length $value;
	$value = lc $value;
	$value =~ s/^\s+//;
	$value =~ s/\s+$//;
	my $want;
	$want = 1 if $value =~ /^(?:1|on|true)$/;
	$want = 0 if $value =~ /^(?:0|off|false)$/;
	unless (defined $want) {
		$c->render(json => { ok => 0, error => 'Give on or off for the theatre.' });
		return;
	}
	my $target = &subs::setting_grabber({ app => 'music', setting => 'remote_target' }) || '';
	$target = '' if $target eq 'local';
	if (length $target) {
		$c->render(json => { ok => 0, error => 'Theatre mode is only on this machine. This Music window is controlling another machine, so it has no theatre to change.' });
		return;
	}
	&Websocket::send('server', { console => &Websocket::console_command('musicTheatre', $want) });
	$c->render(json => { ok => 1, action => 'theatre', value => ($want ? 'on' : 'off') });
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


# A `music` setting read back as a hash. The value is written by this window,
# a controller or the Guide; anything unreadable is treated as absent, so a bad
# row cannot stop a merge.
sub music_setting_hash {
	my $setting = shift;
	my $raw = &subs::setting_grabber({ app => 'music', setting => $setting });
	my $hash = eval { Mojo::JSON::decode_json($raw // '') };
	return ref $hash eq 'HASH' ? $hash : {};
}

# The Video section of the Audio drawer, as the Guide drives it
# (POST /manager/music/video_enhance). A request names only the keys it wants
# to change; the current `video` setting is read and merged, because
# musicVideoSet takes a whole object and would otherwise reset a quality or
# frame rate the request did not mention. The merged object goes through the
# same remote-setting write the Audio drawer uses, so the open window applies
# it at once.
sub action_99749 {
	my $c = shift;
	my $preset = $c->param('preset');
	my $quality = $c->param('quality');
	$preset = (defined $preset && !ref $preset) ? lc $preset : '';
	$quality = (defined $quality && !ref $quality) ? lc $quality : '';
	$preset =~ s/^\s+//;
	$preset =~ s/\s+$//;
	$quality =~ s/^\s+//;
	$quality =~ s/\s+$//;
	if (length $preset && $preset !~ /^(?:off|clean|hd|cinema)$/) {
		$c->render(json => { ok => 0, error => 'Choose Off, Clean, HD or Cinema for the picture.' });
		return;
	}
	if (length $quality && $quality !~ /^(?:720p|1080p|2160p|4320p)$/) {
		$c->render(json => { ok => 0, error => 'Choose 720p, 1080p, 2160p or 4320p for the picture quality.' });
		return;
	}
	unless (length $preset || length $quality) {
		$c->render(json => { ok => 0, error => 'Choose a picture preset or a quality.' });
		return;
	}
	my $video = &music_setting_hash('video');
	$video->{'preset'} = $preset if length $preset;
	$video->{'quality'} = $quality if length $quality;
	my $ok = &music_remote_setting_write('video', Mojo::JSON::encode_json($video));
	$c->render(json => {
		ok => ($ok ? 1 : 0),
		setting => 'video',
		preset => ($video->{'preset'} // ''),
		quality => ($video->{'quality'} // '')
	});
}

# The ten bands the player's equalizer offers, and the same preset curves the
# Audio drawer's buttons use (public/js/music.js: music_eq_freqs and
# music_eq_presets). A preset is expanded here so the saved setting carries its
# bands for the audio engine and the next page load; a band edit starts from
# the saved curve and marks the result custom.
my @music_eq_freqs = (31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000);
my %music_eq_presets = (
	flat      => [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
	rock      => [6, 4, 2, -1, -2, -1, 1, 3, 4, 5],
	pop       => [-1, 1, 3, 4, 2, -1, -1, 1, 2, 2],
	jazz      => [4, 3, 1, 2, -1, -1, 0, 1, 2, 3],
	classical => [4, 3, 2, 1, 0, -1, -1, 0, 1, 2],
	vocal     => [-3, -2, 0, 2, 4, 4, 3, 1, 0, -2],
	bass      => [8, 7, 5, 3, 0, 0, 0, 0, 0, 0],
);

sub music_equalizer_clamp_band {
	my $value = shift;
	return 0 unless defined $value && !ref $value && $value =~ /^[+-]?\d+(?:\.\d+)?$/;
	my $v = 0 + $value;
	$v = int($v * 2 + ($v < 0 ? -0.5 : 0.5)) / 2;
	$v = -12 if $v < -12;
	$v = 12 if $v > 12;
	return $v;
}

# The equalizer, as the Guide drives it (POST /manager/music/equalizer). A
# preset writes a whole curve; a band names one of the ten centre frequencies
# and a gain adds to that band (what "boost 4k by 3 dB" asks for), clamped and
# marked custom. The merged object is written through the same setting path
# the Audio drawer uses.
sub action_99760 {
	my $c = shift;
	my $preset = $c->param('preset');
	my $band = $c->param('band');
	my $gain = $c->param('gain');
	$preset = (defined $preset && !ref $preset) ? lc $preset : '';
	$preset =~ s/^\s+//;
	$preset =~ s/\s+$//;
	if (length $preset && !$music_eq_presets{$preset}) {
		$c->render(json => { ok => 0, error => 'Choose Flat, Rock, Pop, Jazz, Classical, Vocal or Bass.' });
		return;
	}
	my $want_band = (defined $band && !ref $band && $band =~ /^\s*[+]?\d+(?:\.\d+)?\s*$/);
	my $want_gain = (defined $gain && !ref $gain && $gain =~ /^\s*[+-]?\d+(?:\.\d+)?\s*$/);
	if ($want_band != $want_gain) {
		$c->render(json => { ok => 0, error => 'Give both a band and a gain to change one band.' });
		return;
	}
	unless (length $preset || $want_band) {
		$c->render(json => { ok => 0, error => 'Choose a preset, or a band and a gain.' });
		return;
	}
	my $eq = &music_setting_hash('equalizer');
	my @bands = @{ (ref $eq->{'bands'} eq 'ARRAY') ? $eq->{'bands'} : [] };
	@bands = (0) x 10 unless scalar @bands == 10;
	@bands = map { &music_equalizer_clamp_band($_) } @bands;
	my $bass = &music_equalizer_clamp_band($eq->{'bass'});
	$bass = 0 if $bass < 0;
	my $saved_preset = $eq->{'preset'} // 'flat';
	$saved_preset = 'custom' unless exists $music_eq_presets{$saved_preset} || $saved_preset eq 'custom';
	if (length $preset) {
		@bands = map { &music_equalizer_clamp_band($_) } @{ $music_eq_presets{$preset} };
		$bass = 0 if $preset eq 'flat';
		$saved_preset = $preset;
	}
	if ($want_band) {
		my $hz = 0 + $band;
		unless ($hz >= 31 && $hz <= 16000) {
			$c->render(json => { ok => 0, error => 'Choose a band between 31 and 16000 hertz.' });
			return;
		}
		my $at = 0;
		my $near = abs($hz - $music_eq_freqs[0]);
		for my $i (1 .. $#music_eq_freqs) {
			my $d = abs($hz - $music_eq_freqs[$i]);
			if ($d < $near) { $near = $d; $at = $i; }
		}
		$bands[$at] = &music_equalizer_clamp_band($bands[$at] + (0 + $gain));
		$saved_preset = 'custom';
	}
	my $value = Mojo::JSON::encode_json({ bands => \@bands, bass => $bass, preset => $saved_preset });
	my $ok = &music_remote_setting_write('equalizer', $value);
	$c->render(json => {
		ok => ($ok ? 1 : 0),
		setting => 'equalizer',
		preset => $saved_preset,
		band => ($want_band ? 0 + $band : undef),
		bands => \@bands,
		bass => $bass
	});
}

1;
