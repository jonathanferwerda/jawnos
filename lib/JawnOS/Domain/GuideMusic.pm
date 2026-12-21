package subs;

# The Guide's music answers: what the PLAYER is doing, as the Music window
# shows it - now playing, playback state and position, the queue and what
# comes next, the output (speaker or room) the sound goes through, the
# audio-effects rack, and the player settings that have a real read
# (subtitles, normalization, fullscreen, theatre, equalizer preset and the
# video enhancement preset and quality). Read-only and bounded.
#
# This does not duplicate the neighbours that already own their shapes:
# named-track search-and-play stays play_music, the library counts and
# episode shapes stay the media tool, and gallery tiles and recordings
# stay gallery_query. Bare transport (play, pause, stop) and volume stay
# with the transport and sound lanes; changing any of this state stays
# with the music app actions, staged for confirmation as before.
#
# Reads use the same sources the Music window's own route helpers use
# (music_transport_state, music_remote_queue, music_output_catalogue and
# music_audio_fx_read in Manager): the player and queue caches for
# transport and queue, the mao setting and the remote machine list for
# outputs, and the audio_fx setting with the Studio effect catalogue for
# the rack. The helpers themselves live in perl/Music, outside the
# cross-package contract a Domain sub may call into (t/49), so this file
# reads their sources directly and shapes the same answers.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);
use File::Basename qw(basename);

sub _guide_music_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_music_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_music_title_from_file {
	my ($file) = @_;
	my $title = basename($file // '');
	$title =~ s/\.[^.\/]+$// if length $title;
	my $pretty = eval { &subs::format_name($title) };
	return length($pretty // '') ? $pretty : $title;
}

sub _guide_music_player_cache {
	my $row = eval { &subs::cache_get({ app => 'music', context => 'player' }) };
	return ref $row eq 'HASH' ? $row : {};
}

# The transport state, in the shape music_transport_state returns, read
# from the player cache that helper reads.
sub _guide_music_transport {
	my $player = _guide_music_player_cache();
	my $file = $player->{'file'} // '';
	my $title = $player->{'title'} // '';
	$title = _guide_music_title_from_file($file) if !length $title && length $file;
	my $duration = _guide_music_num($player->{'duration'});
	return {
		ok => 1,
		playing => ($player->{'state'} ? 1 : 0),
		file => $file,
		key => ($player->{'key'} // ''),
		title => $title,
		artist => ($player->{'artist'} // ''),
		album => ($player->{'album'} // ''),
		type => ($player->{'type'} // ''),
		currentTime => (_guide_music_num($player->{'currentTime'}) // 0),
		duration => ($duration && $duration > 0 ? $duration : 0),
		muted => ($player->{'muted'} ? 1 : 0),
		fullscreen => (defined $player->{'fullscreen_live'} ? $player->{'fullscreen_live'} : $player->{'fullscreen'}) ? 1 : 0,
	};
}

sub _guide_music_queue_data {
	# The queue cache music_remote_queue reads: its file order, with the
	# player cache file marking the current row.
	my $cache = eval { &subs::cache_get({ app => 'music', context => 'queue' }) };
	$cache = {} unless ref $cache eq 'HASH';
	my $files = ref $cache->{'files'} eq 'ARRAY' ? $cache->{'files'} : [];
	my $transport = _guide_music_transport();
	my $current = $transport->{'file'} // '';
	my @songs;
	foreach my $file (@{$files}) {
		next unless defined $file && length $file;
		my @parts = split m{/}, $file;
		push @songs, {
			file => $file,
			title => _guide_music_title_from_file($file),
			album => (@parts >= 2 && $parts[-2] ne '') ? (eval { &subs::format_name($parts[-2]) } || $parts[-2]) : '',
			artist => (@parts >= 3 && $parts[-3] ne '') ? (eval { &subs::format_name($parts[-3]) } || $parts[-3]) : '',
			current => (length $current && $file eq $current) ? 1 : 0,
		};
	}
	return { ok => 1, total => scalar @songs, songs => \@songs, file => $current };
}

sub _guide_music_outputs_data {
	# The catalogue's own sources: the mao setting names what is on, and the
	# remote machine list names the rooms. Mirrors music_output_catalogue.
	my $settings = eval { &subs::settings_grabber({ app => 'music' }) } || {};
	my $mao = eval { decode_json($settings->{'mao'} // '') } || {};
	$mao = {} unless ref $mao eq 'HASH';
	my $rows = eval { &subs::remote_machine_lister() } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my $self = eval { &subs::signatorial_designer() } || '';
	my (@outputs, %seen);
	my $add = sub {
		my ($key, $label) = @_;
		return unless defined $key && length $key && !$seen{$key}++;
		my $state = $mao->{$key} // 'off';
		$state = 'off' unless $state =~ /^(?:off|on|stereo|left|right)$/;
		push @outputs, { key => $key, label => $label, state => $state, on => ($state =~ /^(?:on|stereo|left|right)$/ ? 1 : 0) };
	};
	my $me_label = eval { &subs::machine_name() } || 'This machine';
	$add->('me', $me_label . ' (internal speaker)');
	$add->('srv', 'Server');
	foreach my $rm (@{$rows}) {
		next unless ref $rm eq 'HASH';
		next if (($rm->{'hostname'} || '') eq 'me' && ($rm->{'ip'} || '') eq '127.0.0.1');
		next if $self && (($rm->{'signatorial'} || '') eq $self);
		my $key = $rm->{'fqdn'} || $rm->{'ip'} || '';
		next unless length $key;
		next if $key =~ /^(?:127\.|localhost$|\[?::1\]?$)/i;
		my $label = eval { &subs::device_hostname_better($rm->{'hostname'}, '', $rm->{'fqdn'}) } || $rm->{'hostname'} || $key;
		$add->($key, $label);
	}
	my $current = 'me';
	foreach my $out (@outputs) {
		if ($out->{'on'}) { $current = $out->{'key'}; last; }
	}
	return { ok => 1, outputs => \@outputs, current => $current };
}

sub _guide_music_effects_data {
	# The rack's own setting, cleaned and labelled the way
	# music_audio_fx_read cleans and labels it from the Studio effect
	# contract ($gb::studio): an insert the contract no longer names is
	# left out when the contract is loaded.
	my $studio = ($gb::studio && ref $gb::studio eq 'HASH') ? $gb::studio : {};
	my $contract = (ref $studio->{'effects'} eq 'HASH') ? $studio->{'effects'} : {};
	my @palette;
	my %catalogue;
	foreach my $name (@{ (ref $studio->{'palette'} eq 'ARRAY') ? $studio->{'palette'} : [ sort keys %{$contract} ] }) {
		next unless defined $name && length $name && $contract->{$name};
		next if $name eq 'stereowidener';
		push @palette, $name;
		$catalogue{$name} = { label => ($contract->{$name}->{'label'} || $name) };
	}
	my $raw = eval { &subs::setting_grabber({ app => 'music', setting => 'audio_fx' }) };
	my $list = eval { decode_json($raw // '') } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my @rack;
	foreach my $insert (@{$list}) {
		next unless ref $insert eq 'HASH' && defined $insert->{'name'} && length $insert->{'name'};
		next if %catalogue && !$catalogue{ $insert->{'name'} };
		my %values;
		my $stored = ref $insert->{'values'} eq 'HASH' ? $insert->{'values'} : {};
		foreach my $control (keys %{$stored}) {
			my $value = $stored->{$control};
			next unless defined $value && !ref $value && $value =~ /^-?\d+(?:\.\d+)?$/;
			$values{$control} = 0 + $value;
		}
		push @rack, { name => $insert->{'name'}, bypass => ($insert->{'bypass'} ? 1 : 0), values => \%values };
	}
	return { ok => 1, rack => \@rack, effects => \%catalogue, palette => \@palette };
}

sub _guide_music_setting_value {
	my ($setting) = @_;
	my $value = eval { &subs::setting_grabber({ app => 'music', setting => $setting }) };
	return defined $value && !ref $value ? $value : '';
}

sub _guide_music_song_text {
	my ($song) = @_;
	return '' unless ref $song eq 'HASH';
	my $text = $song->{'title'} // '';
	$text = _guide_music_title_from_file($song->{'file'}) if !length $text && length($song->{'file'} // '');
	$text .= ' by ' . $song->{'artist'} if length($song->{'artist'} // '');
	$text .= ' from ' . $song->{'album'} if length($song->{'album'} // '') && ($song->{'artist'} // '') ne ($song->{'album'} // '');
	return $text;
}

sub _guide_music_duration_text {
	my ($seconds) = @_;
	return undef unless defined $seconds && $seconds =~ /^[0-9]+(?:\.[0-9]+)?$/ && $seconds > 0;
	my $spoken = eval { &subs::duration_sayer($seconds) };
	return undef unless defined $spoken && length $spoken;
	return $spoken;
}

sub _guide_music_now_playing_speech {
	my ($state) = @_;
	return 'Nothing is loaded in the player.' unless length($state->{'file'} // '') || length($state->{'title'} // '');
	my $text = _guide_music_song_text($state);
	return 'Nothing is loaded in the player.' unless length $text;
	my $verb = $state->{'playing'} ? 'Playing' : 'Paused on';
	return $verb . ' ' . $text . '.';
}

sub _guide_music_setting_speech {
	my ($setting) = @_;
	if ($setting eq 'subtitles') {
		my $value = lc _guide_music_clean(_guide_music_setting_value('subtitles'));
		$value = 'existing' if $value eq 'showing';
		$value = 'none' if $value eq 'hidden';
		return 'Subtitles are off.' if $value eq '' || $value eq 'none' || $value eq 'off';
		return 'Subtitles are on (' . $value . ').' if $value =~ /^(?:existing|always)$/;
		return 'Subtitles are ' . $value . '.';
	}
	if ($setting eq 'normalize') {
		my $value = lc _guide_music_clean(_guide_music_setting_value('normalize'));
		return 'Volume normalization is off.' if $value eq '' || $value eq 'off';
		return 'Volume normalization is ' . $value . '.';
	}
	if ($setting eq 'fullscreen') {
		my $state = _guide_music_transport();
		return $state->{'fullscreen'} ? 'The picture is full screen.' : 'The picture is not full screen.';
	}
	if ($setting eq 'theatre') {
		my $mode = lc _guide_music_clean(_guide_music_player_cache()->{'theatre_mode'} // '');
		return ($mode eq 'on') ? 'Theatre mode is on.' : 'Theatre mode is off.';
	}
	if ($setting eq 'equalizer') {
		my $eq = eval { decode_json(_guide_music_setting_value('equalizer')) } || {};
		$eq = {} unless ref $eq eq 'HASH';
		my $preset = lc _guide_music_clean($eq->{'preset'} // '');
		$preset = 'flat' unless length $preset;
		my $speech = 'Equalizer preset: ' . $preset;
		my $bands = ref $eq->{'bands'} eq 'ARRAY' ? $eq->{'bands'} : [];
		if (@{$bands}) {
			my @rows;
			foreach my $i (0 .. $#{$bands}) {
				my $gain = _guide_music_num($bands->[$i]);
				next unless defined $gain && $gain != 0;
				push @rows, $gain;
			}
			$speech .= ' (' . @rows . ' band' . (@rows == 1 ? '' : 's') . ' moved)' if @rows;
		}
		my $bass = _guide_music_num($eq->{'bass'});
		$speech .= ', bass boost ' . $bass if defined $bass && $bass > 0;
		return $speech . '.';
	}
	if ($setting eq 'video') {
		my $video = eval { decode_json(_guide_music_setting_value('video')) } || {};
		$video = {} unless ref $video eq 'HASH';
		my $preset = lc _guide_music_clean($video->{'preset'} // '');
		my $quality = lc _guide_music_clean($video->{'quality'} // '');
		my @parts;
		push @parts, 'preset ' . $preset if length $preset;
		push @parts, 'quality ' . $quality if length $quality;
		return 'Video enhancement is off.' unless @parts;
		return 'Video enhancement: ' . join(', ', @parts) . '.';
	}
	return undef;
}

# Answer one music question. $args: mode (now_playing, playback, queue,
# next, outputs, output, effects, effect, setting, status), setting,
# index, name (an effect), count, timestamp. Returns {ok, speech} or
# {ok => 0, error}.
sub guide_music_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_music_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'now_playing' if $mode eq 'playing' || $mode eq 'current' || $mode eq 'now';
	$mode = 'playback' if $mode eq 'state' || $mode eq 'position' || $mode eq 'progress';
	$mode = 'next' if $mode eq 'queue_next' || $mode eq 'coming_up';
	$mode = 'output' if $mode eq 'music_output' || $mode eq 'speaker';
	$mode = 'outputs' if $mode eq 'speakers' || $mode eq 'rooms';
	$mode = 'effects' if $mode eq 'fx' || $mode eq 'rack';
	$mode = 'status' if $mode eq 'summary' || $mode eq 'player';
	$mode = 'setting' if $mode eq 'settings' && length _guide_music_clean($args->{'setting'});
	$mode = 'now_playing' unless length $mode;
	my %known = map { $_ => 1 } qw(now_playing playback queue next outputs output effects effect setting status);
	return { ok => 0, error => 'I could not read that music question.' } unless $known{$mode};

	my $count = _guide_music_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	# Declines with a reason: volume belongs to the sound app's own lane,
	# never a music setting read here.
	if ($mode eq 'setting') {
		my $wanted = lc _guide_music_clean($args->{'setting'});
		$wanted = 'normalize' if $wanted =~ /^normali[sz]/;
		$wanted = 'theatre' if $wanted eq 'theater';
		return { ok => 0, error => 'Volume is the sound app\'s, not the player\'s.' } if $wanted eq 'volume';
		my %readable = map { $_ => 1 } qw(subtitles normalize fullscreen theatre equalizer video);
		return { ok => 1, speech => 'What setting did you mean - subtitles, normalization, full screen, theatre, the equalizer or the video enhancement?' }
			unless length $wanted;
		return { ok => 0, error => 'I could not read that player setting.' } unless $readable{$wanted};
		my $speech = _guide_music_setting_speech($wanted);
		return { ok => 0, error => 'I could not read that player setting.' } unless defined $speech;
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'now_playing') {
		return { ok => 1, speech => _guide_music_now_playing_speech(_guide_music_transport()) };
	}

	if ($mode eq 'playback') {
		my $state = _guide_music_transport();
		return { ok => 1, speech => 'Nothing is loaded in the player.' }
			unless length($state->{'file'} // '') || length($state->{'title'} // '');
		my $text = _guide_music_song_text($state);
		my $speech = $text . ($state->{'playing'} ? ' is playing' : ' is paused');
		my $into = _guide_music_duration_text($state->{'currentTime'});
		my $of = _guide_music_duration_text($state->{'duration'});
		$speech .= ', ' . $into . ' in' if defined $into;
		$speech .= ' of ' . $of if defined $of && defined $into;
		$speech .= '; ' . ((0 + ($state->{'duration'} // 0)) - (0 + ($state->{'currentTime'} // 0)) > 0 && defined $of
			? (_guide_music_duration_text((0 + $state->{'duration'}) - (0 + ($state->{'currentTime'} // 0))) // '') . ' left'
			: 'length unknown') if defined $of || !defined $into;
		$speech .= ', muted' if $state->{'muted'};
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'queue' || $mode eq 'next') {
		my $queue = _guide_music_queue_data();
		my $songs = ref $queue->{'songs'} eq 'ARRAY' ? $queue->{'songs'} : [];
		my $total = _guide_music_num($queue->{'total'});
		$total = scalar @{$songs} unless defined $total;
		my ($at) = grep { ref $songs->[$_] eq 'HASH' && $songs->[$_]->{'current'} } 0 .. $#{$songs};
		if ($mode eq 'next') {
			return { ok => 1, speech => 'The queue is empty.' } unless @{$songs};
			if (!defined $at) {
				return { ok => 1, speech => 'What is playing is not in the queue I can see, so I cannot name what comes next.' };
			}
			return { ok => 1, speech => 'Nothing comes next in the queue.' } unless defined $songs->[$at + 1];
			return { ok => 1, speech => 'Next in the queue: ' . _guide_music_song_text($songs->[$at + 1]) . '.' };
		}
		return { ok => 1, speech => 'The queue is empty.' } unless @{$songs};
		my $last = @{$songs} < $count ? $#{$songs} : $count - 1;
		my @spoken;
		foreach my $i (0 .. $last) {
			my $song = $songs->[$i];
			my $row = _guide_music_song_text($song);
			$row .= ' (now playing)' if $song->{'current'};
			push @spoken, $row;
		}
		my $speech = 'Queue (' . $total . ' track' . ($total == 1 ? '' : 's') . '): ' . join('; ', @spoken);
		$speech .= '; and ' . ($total - $count) . ' more' if $total > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'outputs' || $mode eq 'output') {
		my $data = _guide_music_outputs_data();
		my $outputs = ref $data->{'outputs'} eq 'ARRAY' ? $data->{'outputs'} : [];
		my $current = _guide_music_clean($data->{'current'});
		my ($current_row) = grep { ref $_ eq 'HASH' && ($_->{'key'} // '') eq $current } @{$outputs};
		$current_row = $outputs->[0] unless $current_row;
		if ($mode eq 'output') {
			return { ok => 1, speech => 'Music goes through ' . ($current_row->{'label'} // $current) . '.' } if $current_row;
			return { ok => 1, speech => 'No output is listed for the player.' };
		}
		return { ok => 1, speech => 'No outputs are listed for the player.' } unless @{$outputs};
		my @spoken;
		foreach my $out (@{$outputs}) {
			next unless ref $out eq 'HASH';
			my $row = ($out->{'label'} // $out->{'key'} // '');
			$row .= ' (' . ($out->{'state'} // 'off') . ')' if length($out->{'state'} // '');
			$row .= ' - current' if $current_row && ($out->{'key'} // '') eq ($current_row->{'key'} // '');
			push @spoken, $row;
		}
		return { ok => 1, speech => 'Outputs: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'effects' || $mode eq 'effect') {
		my $data = _guide_music_effects_data();
		my $rack = ref $data->{'rack'} eq 'ARRAY' ? $data->{'rack'} : [];
		my $catalogue = ref $data->{'effects'} eq 'HASH' ? $data->{'effects'} : {};
		my $label_of = sub {
			my ($insert) = @_;
			my $name = $insert->{'name'} // '';
			my $label = $catalogue->{$name}->{'label'} // $name;
			return $label;
		};
		my $insert_text = sub {
			my ($i) = @_;
			my $insert = $rack->[$i];
			my $text = ($i + 1) . ' ' . $label_of->($insert) . ($insert->{'bypass'} ? ' (bypassed)' : ' (on)');
			my $values = ref $insert->{'values'} eq 'HASH' ? $insert->{'values'} : {};
			my @controls;
			foreach my $control (sort keys %{$values}) {
				push @controls, $control . ' ' . $values->{$control};
			}
			$text .= ': ' . join(', ', @controls) if @controls;
			return $text;
		};
		if ($mode eq 'effect') {
			my $index = _guide_music_num($args->{'index'});
			my $name = lc _guide_music_clean($args->{'name'});
			my $at;
			if (defined $index && $index >= 1) {
				$at = int($index) - 1;
				$at = undef if $at > $#{$rack};
			}
			elsif (length $name) {
				my @hits = grep { lc($rack->[$_]->{'name'} // '') eq $name || lc($label_of->($rack->[$_])) eq $name } 0 .. $#{$rack};
				$at = $hits[0] if @hits == 1;
				return { ok => 1, speech => 'No effect called ' . _guide_music_clean($args->{'name'}) . ' is in the rack.' } if @hits != 1;
			}
			else {
				$at = 0 if @{$rack};
			}
			return { ok => 1, speech => 'The effects rack is empty.' } unless defined $at && ref $rack->[$at] eq 'HASH';
			return { ok => 1, speech => 'Effect ' . $insert_text->($at) . '.' };
		}
		return { ok => 1, speech => 'The effects rack is empty.' } unless @{$rack};
		my $last = @{$rack} < $count ? $#{$rack} : $count - 1;
		my @spoken = map { $insert_text->($_) } 0 .. $last;
		my $speech = 'Effects rack (' . scalar(@{$rack}) . '): ' . join('; ', @spoken);
		my $palette = ref $data->{'palette'} eq 'ARRAY' ? $data->{'palette'} : [];
		if (@{$palette} && @{$palette} <= 20) {
			$speech .= '. Palette: ' . join(', ', @{$palette});
		}
		return { ok => 1, speech => $speech . '.' };
	}

	# status: one bounded line over the player as a whole.
	my $state = _guide_music_transport();
	my @parts;
	my $now_speech = _guide_music_now_playing_speech($state);
	$now_speech =~ s/\.\s*$//;
	push @parts, $now_speech;
	my $data = _guide_music_outputs_data();
	my $outputs = ref $data->{'outputs'} eq 'ARRAY' ? $data->{'outputs'} : [];
	my ($on_now) = grep { ref $_ eq 'HASH' && $_->{'on'} } @{$outputs};
	push @parts, 'through ' . ($on_now->{'label'} // $on_now->{'key'} // '') if $on_now;
	my $effects = _guide_music_effects_data();
	my $rack = ref $effects->{'rack'} eq 'ARRAY' ? $effects->{'rack'} : [];
	push @parts, scalar(@{$rack}) . ' effect' . (@{$rack} == 1 ? '' : 's') . ' in the rack';
	my $queue = _guide_music_queue_data();
	my $total = _guide_music_num($queue->{'total'});
	push @parts, 'queue of ' . ($total // 0) if defined $total && $total > 0;
	return { ok => 1, speech => join('; ', @parts) . '.' };
}

1;
