package subs;

# The Guide's studio answers: what the STUDIO is doing, as its window shows
# it - the song that was open last and the saved songs, the engine
# transport's state, position, tempo and loop, the audio engine itself
# (state, backend, device, rate and buffer), an honest latency line, the
# effect palette and one effect's controls, the saved pedalboards and
# mastering racks and one board or rack in full, and the few Studio
# settings that have a real read (channel count, pedal zoom, latency
# hint). Read-only and bounded.
#
# This does not duplicate the neighbours that already own their shapes:
# the Music app owns playback, the queue, the outputs and the player
# equalizer (music_query and the music app actions) - this tool declines
# those modes outright; volume stays with the sound app; the synth's
# presets and patches stay with the Synth panel (a sibling surface), so
# synth shapes decline here too. Bare play/pause/stop stay with the
# transport lane. Readings about the studio effects ENGINE - its rack
# catalogue, the saved pedalboards and master racks, and its latency -
# are this tool's.
#
# Reads use the same sources the Studio window's own routes use: the
# last_song setting and the studio song rows for songs (the sources the
# last_song route reads); the live engine client
# (JawnOS::Audio::Engine, the same client lib/JawnOS/Domain/Audio.pm
# dials from this layer) for transport and engine status; the
# pedalboards and master_racks settings for the saved libraries
# (settings_grabber already serves the house row for those two, exactly
# as the page reads them); and the $gb::studio effect contract for the
# palette and one effect's controls. No round-trip latency number is
# ever stored by the panel - the meter measures on demand - so the
# latency mode reports the engine's own backend and buffer and says
# plainly that measuring is the staged latency action, never inventing
# a round-trip figure. Nothing here calls a Manager sub (t/49).

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);
use Scalar::Util qw(blessed);

sub _guide_studio_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_studio_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_studio_name {
	my ($app) = @_;
	$app = _guide_studio_clean($app);
	return '' unless length $app;
	my $pretty = eval { &subs::format_name($app) };
	return length($pretty // '') ? $pretty : $app;
}

# The song rows the Studio window lists: appointments of type studio,
# newest first.
sub _guide_studio_songs {
	my $rows = eval {
		&subs::db_query('select uuid, app, type, timestamp from appointments where type = ? order by cast(timestamp as integer) desc limit 500', 'studio')->hashes;
	} || [];
	$rows = $rows->to_array if blessed($rows) && $rows->can('to_array');
	$rows = [] unless ref $rows eq 'ARRAY';
	my @songs;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH' && length($row->{'uuid'} // '');
		push @songs, {
			uuid => ($row->{'uuid'} // ''),
			app => ($row->{'app'} // ''),
			name => (_guide_studio_name($row->{'app'}) || 'studio song'),
			timestamp => $row->{'timestamp'},
		};
	}
	return \@songs;
}

# The last song, read the way the last_song route reads it: the setting's
# uuid, then the row it names. undef when there is none.
sub _guide_studio_last_song {
	my $uuid = eval { &subs::setting_grabber({ app => 'studio', setting => 'last_song' }) } // '';
	$uuid = '' unless defined $uuid && !ref $uuid && "$uuid" =~ /^[A-Za-z0-9_\-]+$/;
	return undef unless length $uuid;
	foreach my $song (@{ _guide_studio_songs() }) {
		return $song if ($song->{'uuid'} // '') eq $uuid;
	}
	return undef;
}

# The live transport fragment, relayed by the engine client the
# transport route dials. {} when the engine does not answer.
sub _guide_studio_transport_data {
	my $answer = eval {
		require JawnOS::Audio::Engine;
		&JawnOS::Audio::Engine::audio_engine_transport('status');
	};
	return {} unless ref $answer eq 'HASH' && $answer->{'ok'};
	my $transport = ref $answer->{'transport'} eq 'HASH' ? $answer->{'transport'} : {};
	return $transport;
}

# The engine's own status line: its state, backend, device, rate,
# period and buffer. {} when the engine does not answer.
sub _guide_studio_engine_data {
	my $answer = eval {
		require JawnOS::Audio::Engine;
		&JawnOS::Audio::Engine::audio_engine_status();
	};
	return {} unless ref $answer eq 'HASH' && $answer->{'ok'};
	return $answer;
}

sub _guide_studio_settings {
	my $settings = eval { &subs::settings_grabber({ app => 'studio' }) };
	return ref $settings eq 'HASH' ? $settings : {};
}

# One saved library (pedalboards or master_racks), tombstones dropped,
# in the stored order (newest-used first, as the dropdowns draw it).
sub _guide_studio_library {
	my ($setting) = @_;
	my $settings = _guide_studio_settings();
	my $list = eval { decode_json($settings->{$setting} // '') } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my @entries;
	foreach my $entry (@{$list}) {
		next unless ref $entry eq 'HASH' && length($entry->{'name'} // '');
		next if $entry->{'deleted'};
		push @entries, $entry;
	}
	return \@entries;
}

# The effect catalogue: the palette in contract order, each name with
# its label and controls.
sub _guide_studio_catalogue {
	my $studio = ($gb::studio && ref $gb::studio eq 'HASH') ? $gb::studio : {};
	my $contract = (ref $studio->{'effects'} eq 'HASH') ? $studio->{'effects'} : {};
	my @palette;
	foreach my $name (@{ (ref $studio->{'palette'} eq 'ARRAY') ? $studio->{'palette'} : [ sort keys %{$contract} ] }) {
		next unless defined $name && length $name && $contract->{$name} && ref $contract->{$name} eq 'HASH';
		push @palette, $name;
	}
	return { palette => \@palette, effects => $contract };
}

sub _guide_studio_effect_label {
	my ($catalogue, $name) = @_;
	my $entry = $catalogue->{'effects'}->{$name};
	return ($entry && ref $entry eq 'HASH' && length($entry->{'label'} // '')) ? $entry->{'label'} : ($name // '');
}

sub _guide_studio_values_text {
	my ($values) = @_;
	return '' unless ref $values eq 'HASH';
	my @parts;
	foreach my $control (sort keys %{$values}) {
		my $value = $values->{$control};
		next unless defined $value && !ref $value && length "$value";
		push @parts, $control . ' ' . $value;
	}
	return join(', ', @parts);
}

# One saved-library entry found by name (exact, case-insensitive) or by
# 1-based index into the live entries. undef when nothing settles.
sub _guide_studio_library_find {
	my ($entries, $name, $index) = @_;
	my $at = _guide_studio_num($index);
	if (defined $at && $at >= 1) {
		$at = int($at) - 1;
		return undef if $at > $#{$entries};
		return $entries->[$at];
	}
	my $want = lc _guide_studio_clean($name);
	if (length $want) {
		my @hits = grep { lc($entries->[$_]->{'name'} // '') eq $want } 0 .. $#{$entries};
		return $entries->[$hits[0]] if @hits == 1;
		return undef;
	}
	return $entries->[0] if @{$entries};
	return undef;
}

# Where a named effect is saved: the first saved pedalboard or master
# rack whose chain carries it, with its saved state. '' when no saved
# chain names it.
sub _guide_studio_effect_saved_text {
	my ($name) = @_;
	foreach my $board (@{ _guide_studio_library('pedalboards') }) {
		my $chain = ref $board->{'chain'} eq 'ARRAY' ? $board->{'chain'} : [];
		foreach my $insert (@{$chain}) {
			next unless ref $insert eq 'HASH' && ($insert->{'name'} // '') eq $name;
			my $text = 'Saved in pedalboard ' . ($board->{'name'} // '') . ': ' . ($insert->{'bypass'} ? 'bypassed' : 'on');
			my $values = _guide_studio_values_text($insert->{'values'});
			$text .= ', ' . $values if length $values;
			return $text;
		}
	}
	foreach my $rack (@{ _guide_studio_library('master_racks') }) {
		my $chain = ref $rack->{'rack'} eq 'ARRAY' ? $rack->{'rack'} : [];
		foreach my $insert (@{$chain}) {
			next unless ref $insert eq 'HASH' && ($insert->{'name'} // '') eq $name;
			my $text = 'Saved in master rack ' . ($rack->{'name'} // '') . ': ' . ($insert->{'on'} ? 'on' : 'off');
			my $values = _guide_studio_values_text($insert->{'controls'});
			$text .= ', ' . $values if length $values;
			return $text;
		}
	}
	return '';
}

sub _guide_studio_position_text {
	my ($seconds) = @_;
	return undef unless defined $seconds && $seconds =~ /^[0-9]+(?:\.[0-9]+)?$/;
	my $spoken = eval { &subs::duration_sayer($seconds) };
	return (defined $spoken && length $spoken) ? $spoken : undef;
}

sub _guide_studio_buffer_ms {
	my ($engine) = @_;
	my $buffer = _guide_studio_num($engine->{'buffer'});
	my $rate = _guide_studio_num($engine->{'rate'});
	return undef unless defined $buffer && defined $rate && $buffer > 0 && $rate > 0;
	return sprintf('%.1f', $buffer / $rate * 1000);
}

# Answer one studio question. $args: mode (status, last_song, songs,
# transport, engine, latency, effects, effect, pedalboards, pedalboard,
# master_racks, rack, setting), name, q/search, setting, index, count,
# timestamp. Returns {ok, speech} or {ok => 0, error}.
sub guide_studio_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_studio_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'last_song' if $mode eq 'last' || $mode eq 'song' || $mode eq 'open_song';
	$mode = 'songs' if $mode eq 'list' || $mode eq 'library' || $mode eq 'saved_songs';
	$mode = 'transport' if $mode eq 'state' || $mode eq 'playback' || $mode eq 'position' || $mode eq 'progress' || $mode eq 'player';
	$mode = 'engine' if $mode eq 'engine_status' || $mode eq 'audio_engine';
	$mode = 'effects' if $mode eq 'fx' || $mode eq 'palette' || $mode eq 'catalogue' || $mode eq 'catalog';
	$mode = 'pedalboards' if $mode eq 'boards' || $mode eq 'pedals' || $mode eq 'presets';
	$mode = 'pedalboard' if $mode eq 'board' || $mode eq 'preset';
	$mode = 'master_racks' if $mode eq 'racks' || $mode eq 'master' || $mode eq 'mastering_racks';
	$mode = 'rack' if $mode eq 'master_rack';
	$mode = 'setting' if $mode eq 'settings' && length _guide_studio_clean($args->{'setting'});
	$mode = 'status' unless length $mode;
	my %known = map { $_ => 1 } qw(status last_song songs transport engine latency effects effect pedalboards pedalboard master_racks rack setting);
	# Declines with a reason: the Music app owns its player, and the
	# Synth panel owns its presets.
	if ($mode =~ /^(?:outputs?|queue|volume|synth)$/) {
		return { ok => 0, error => 'Outputs, the queue and playback belong to the Music app, not the Studio.' }
			if $mode =~ /^(?:outputs?|queue)$/;
		return { ok => 0, error => 'Volume is the sound app\'s, not the Studio\'s.' } if $mode eq 'volume';
		return { ok => 0, error => 'Synth presets belong to the Synth panel, not the Studio here.' };
	}
	return { ok => 0, error => 'I could not read that studio question.' } unless $known{$mode};

	my $count = _guide_studio_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	if ($mode eq 'setting') {
		my $wanted = lc _guide_studio_clean($args->{'setting'});
		return { ok => 0, error => 'Volume is the sound app\'s, not the Studio\'s.' } if $wanted eq 'volume';
		return { ok => 0, error => 'Playback outputs belong to the Music app, not the Studio.' }
			if $wanted =~ /^(?:output|outputs|queue|equalizer|equaliser)$/;
		return { ok => 0, error => 'Synth presets belong to the Synth panel, not the Studio here.' }
			if $wanted =~ /^synth/;
		my %readable = map { $_ => 1 } qw(channel_count pedal_zoom latency_hint channels zoom latency);
		return { ok => 1, speech => 'What setting did you mean - the channel count, the pedal zoom, or the latency hint?' }
			unless length $wanted;
		return { ok => 0, error => 'I could not read that studio setting.' } unless $readable{$wanted};
		$wanted = 'channel_count' if $wanted eq 'channels';
		$wanted = 'pedal_zoom' if $wanted eq 'zoom';
		$wanted = 'latency_hint' if $wanted eq 'latency';
		my $value = _guide_studio_settings()->{$wanted};
		$value = '' unless defined $value && !ref $value;
		if ($wanted eq 'channel_count') {
			return { ok => 1, speech => 'The Studio channel count is ' . (length $value ? $value : '1 (the default)') . '.' };
		}
		if ($wanted eq 'pedal_zoom') {
			return { ok => 1, speech => 'The pedalboard zoom is ' . (length $value ? $value : '1 (the default)') . '.' };
		}
		return { ok => 1, speech => 'The latency hint is ' . (length $value ? $value : 'interactive (the default)') . '.' };
	}

	if ($mode eq 'last_song') {
		my $song = _guide_studio_last_song();
		return { ok => 1, speech => 'There is no last studio song yet.' } unless $song;
		return { ok => 1, speech => 'The last studio song open was ' . $song->{'name'} . '.' };
	}

	if ($mode eq 'songs') {
		my $q = lc _guide_studio_clean($args->{'q'} // $args->{'search'} // '');
		my @songs = @{ _guide_studio_songs() };
		if (length $q) {
			@songs = grep { index(lc($_->{'name'}), $q) >= 0 || index(lc($_->{'app'}), $q) >= 0 } @songs;
			return { ok => 1, speech => 'No studio songs match ' . _guide_studio_clean($args->{'q'} // $args->{'search'}) . '.' } unless @songs;
		}
		return { ok => 1, speech => 'There are no saved studio songs yet.' } unless @songs;
		my $last = @songs < $count ? $#songs : $count - 1;
		my @spoken = map { $songs[$_]->{'name'} } 0 .. $last;
		my $speech = 'Studio songs (' . scalar(@songs) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@songs - $count) . ' more' if @songs > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'transport') {
		my $transport = _guide_studio_transport_data();
		my $state = lc _guide_studio_clean($transport->{'state'});
		return { ok => 1, speech => 'The studio audio engine is not answering, so I cannot read its transport.' }
			unless length $state;
		my @parts;
		push @parts, 'The studio transport is ' . $state;
		my $position = _guide_studio_position_text($transport->{'position'});
		push @parts, 'at ' . $position if defined $position;
		my $bpm = _guide_studio_num($transport->{'bpm'});
		push @parts, $bpm . ' bpm' if defined $bpm && $bpm > 0;
		my $beats = _guide_studio_num($transport->{'beats_per_bar'});
		push @parts, $beats . ' beats to the bar' if defined $beats && $beats >= 1;
		my $loop_start = _guide_studio_num($transport->{'loop_start'});
		my $loop_end = _guide_studio_num($transport->{'loop_end'});
		if (defined $loop_start && defined $loop_end && $loop_end > $loop_start) {
			my $from = _guide_studio_position_text($loop_start);
			my $to = _guide_studio_position_text($loop_end);
			push @parts, 'looping from ' . $from . ' to ' . $to if defined $from && defined $to;
		}
		my $error = _guide_studio_clean($transport->{'error'});
		push @parts, 'last error: ' . $error if length $error;
		return { ok => 1, speech => join(', ', @parts) . '.' };
	}

	if ($mode eq 'engine' || $mode eq 'latency') {
		my $engine = _guide_studio_engine_data();
		my $state = lc _guide_studio_clean($engine->{'state'});
		return { ok => 1, speech => 'The studio audio engine is not answering.' }
			unless length $state;
		my $backend = _guide_studio_clean($engine->{'backend'});
		my $device = _guide_studio_clean($engine->{'device'});
		my $rate = _guide_studio_num($engine->{'rate'});
		my $buffer_ms = _guide_studio_buffer_ms($engine);
		if ($mode eq 'latency') {
			my @parts;
			push @parts, 'No round-trip latency is stored for the studio engine: measuring it runs the meter on demand';
			push @parts, 'on the ' . $backend . ' backend' if length $backend;
			push @parts, 'its buffer is ' . $buffer_ms . ' milliseconds' if defined $buffer_ms;
			push @parts, 'at ' . $rate . ' Hz' if defined $rate && $rate > 0;
			return { ok => 1, speech => join('; ', @parts) . '.' };
		}
		my @parts = ('The audio engine is ' . $state);
		push @parts, 'on ' . $backend if length $backend;
		push @parts, 'device ' . $device if length $device;
		push @parts, 'at ' . $rate . ' Hz' if defined $rate && $rate > 0;
		push @parts, 'buffer ' . $buffer_ms . ' milliseconds' if defined $buffer_ms;
		push @parts, 'streaming its monitor' if $engine->{'streaming'};
		return { ok => 1, speech => join(', ', @parts) . '.' };
	}

	if ($mode eq 'effects' || $mode eq 'effect') {
		my $catalogue = _guide_studio_catalogue();
		my $palette = ref $catalogue->{'palette'} eq 'ARRAY' ? $catalogue->{'palette'} : [];
		my $label_of = sub { _guide_studio_effect_label($catalogue, $_[0]) };
		if ($mode eq 'effect') {
			my $index = _guide_studio_num($args->{'index'});
			my $name = lc _guide_studio_clean($args->{'name'});
			my $at;
			if (defined $index && $index >= 1) {
				$at = int($index) - 1;
				$at = undef if $at > $#{$palette};
			}
			elsif (length $name) {
				my @hits = grep { lc($palette->[$_]) eq $name || lc($label_of->($palette->[$_])) eq $name } 0 .. $#{$palette};
				return { ok => 1, speech => 'No effect called ' . _guide_studio_clean($args->{'name'}) . ' is in the studio palette.' } if @hits != 1;
				$at = $hits[0];
			}
			else {
				$at = 0 if @{$palette};
			}
			return { ok => 1, speech => 'The studio effect palette is empty.' } unless defined $at && defined $palette->[$at];
			my $effect = $catalogue->{'effects'}->{ $palette->[$at] } || {};
			my @controls;
			my $stored = ref $effect->{'controls'} eq 'ARRAY' ? $effect->{'controls'} : [];
			foreach my $control (@{$stored}) {
				next unless ref $control eq 'HASH' && length($control->{'control'} // '') && length($control->{'label'} // $control->{'control'});
				my $row = ($control->{'label'} || $control->{'control'});
				my $options = ref $control->{'options'} eq 'ARRAY' ? $control->{'options'} : [];
				$row .= ' (' . join(', ', @{$options}) . ')' if @{$options};
				push @controls, $row;
			}
			my $speech = $label_of->($palette->[$at]) . ' controls: ' . (@controls ? join(', ', @controls) : 'none listed') . '.';
			my $saved = _guide_studio_effect_saved_text($palette->[$at]);
			$speech .= ' ' . $saved . '.' if length $saved;
			return { ok => 1, speech => $speech };
		}
		return { ok => 1, speech => 'The studio effect palette is empty.' } unless @{$palette};
		my $last = @{$palette} < $count ? $#{$palette} : $count - 1;
		my @spoken = map { $label_of->($palette->[$_]) } 0 .. $last;
		my $speech = 'Studio effects (' . scalar(@{$palette}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$palette} - $count) . ' more' if @{$palette} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'pedalboards' || $mode eq 'pedalboard') {
		my $entries = _guide_studio_library('pedalboards');
		if ($mode eq 'pedalboard') {
			my $entry = _guide_studio_library_find($entries, $args->{'name'}, $args->{'index'});
			return { ok => 1, speech => 'No saved pedalboard matches that.' }
				if !$entry && @{$entries};
			return { ok => 1, speech => 'There are no saved pedalboards.' } unless $entry;
			my $chain = ref $entry->{'chain'} eq 'ARRAY' ? $entry->{'chain'} : [];
			my @spoken;
			foreach my $i (0 .. $#{$chain}) {
				my $insert = $chain->[$i];
				next unless ref $insert eq 'HASH' && length($insert->{'name'} // '');
				my $row = ($i + 1) . ' ' . $insert->{'name'} . ($insert->{'bypass'} ? ' (bypassed)' : ' (on)');
				my $values = _guide_studio_values_text($insert->{'values'});
				$row .= ': ' . $values if length $values;
				push @spoken, $row;
			}
			return { ok => 1, speech => 'Pedalboard ' . ($entry->{'name'} // '') . ' is empty.' } unless @spoken;
			return { ok => 1, speech => 'Pedalboard ' . ($entry->{'name'} // '') . ' (' . scalar(@spoken) . '): ' . join('; ', @spoken) . '.' };
		}
		return { ok => 1, speech => 'There are no saved pedalboards.' } unless @{$entries};
		my $last = @{$entries} < $count ? $#{$entries} : $count - 1;
		my @spoken = map { ($entries->[$_]->{'name'} // '') } 0 .. $last;
		my $speech = 'Saved pedalboards (' . scalar(@{$entries}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$entries} - $count) . ' more' if @{$entries} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'master_racks' || $mode eq 'rack') {
		my $entries = _guide_studio_library('master_racks');
		if ($mode eq 'rack') {
			my $entry = _guide_studio_library_find($entries, $args->{'name'}, $args->{'index'});
			return { ok => 1, speech => 'No saved master rack matches that.' }
				if !$entry && @{$entries};
			return { ok => 1, speech => 'There are no saved master racks.' } unless $entry;
			my $chain = ref $entry->{'rack'} eq 'ARRAY' ? $entry->{'rack'} : [];
			my @spoken;
			foreach my $i (0 .. $#{$chain}) {
				my $insert = $chain->[$i];
				next unless ref $insert eq 'HASH' && length($insert->{'name'} // '');
				my $row = ($i + 1) . ' ' . $insert->{'name'} . ($insert->{'on'} ? ' (on)' : ' (off)');
				my $values = _guide_studio_values_text($insert->{'controls'});
				$row .= ': ' . $values if length $values;
				push @spoken, $row;
			}
			return { ok => 1, speech => 'Master rack ' . ($entry->{'name'} // '') . ' is empty.' } unless @spoken;
			return { ok => 1, speech => 'Master rack ' . ($entry->{'name'} // '') . ' (' . scalar(@spoken) . '): ' . join('; ', @spoken) . '.' };
		}
		return { ok => 1, speech => 'There are no saved master racks.' } unless @{$entries};
		my $last = @{$entries} < $count ? $#{$entries} : $count - 1;
		my @spoken = map { ($entries->[$_]->{'name'} // '') } 0 .. $last;
		my $speech = 'Saved master racks (' . scalar(@{$entries}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$entries} - $count) . ' more' if @{$entries} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# status: one bounded line over the studio as a whole, each part
	# only when its own source answered.
	my @parts;
	my $song = _guide_studio_last_song();
	push @parts, 'last song ' . $song->{'name'} if $song;
	my $transport = _guide_studio_transport_data();
	my $state = lc _guide_studio_clean($transport->{'state'});
	push @parts, 'transport ' . $state if length $state;
	my $engine = _guide_studio_engine_data();
	if (length _guide_studio_clean($engine->{'state'})) {
		push @parts, 'engine ' . lc _guide_studio_clean($engine->{'state'});
	}
	push @parts, scalar(@{ _guide_studio_library('pedalboards') }) . ' saved pedalboards';
	push @parts, scalar(@{ _guide_studio_library('master_racks') }) . ' saved master racks';
	return { ok => 1, speech => 'Studio: ' . join('; ', @parts) . '.' };
}

# Read-only Studio summary for the native Studio screen. Reads the song rows
# and the engine/transport status from the domain/settings seam only - no Mojo
# controller or open browser window is required.
sub studio_overview {
	my $songs = _guide_studio_songs();
	my $last = _guide_studio_last_song();
	my $engine = _guide_studio_engine_data();
	my $transport = _guide_studio_transport_data();
	my @out;
	foreach my $song (@{ ref $songs eq 'ARRAY' ? $songs : [] }) {
		next unless ref $song eq 'HASH';
		my $name = _guide_studio_clean($song->{'name'});
		$name = 'studio song' unless length $name;
		push @out, {
			uuid => defined $song->{'uuid'} ? "$song->{'uuid'}" : '',
			app => defined $song->{'app'} ? "$song->{'app'}" : '',
			name => $name,
			at => _guide_studio_num($song->{'timestamp'}) // 0,
		};
	}
	return {
		ok => 1,
		songs => \@out,
		last_uuid => ($last && defined $last->{'uuid'}) ? "$last->{'uuid'}" : '',
		last_name => ($last && defined $last->{'name'}) ? "$last->{'name'}" : '',
		engine => {
			state => lc _guide_studio_clean($engine->{'state'}),
			backend => _guide_studio_clean($engine->{'backend'}),
			device => _guide_studio_clean($engine->{'device'}),
		},
		transport => { state => lc _guide_studio_clean($transport->{'state'}) },
		pedalboards => scalar @{ _guide_studio_library('pedalboards') },
		master_racks => scalar @{ _guide_studio_library('master_racks') },
	};
}

1;
