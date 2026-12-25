package subs;

# The Guide's sound answers: the Sound panel's own reading on this machine -
# the default output and input and their volumes and mute, the other outputs
# and inputs the panel lists, the sound targets the Guide can name (the
# master output, the house channels, the open apps, the live streams and the
# other sinks and sources), the house channels' stored levels, and the house
# level with the app profiles under it. Read-only and bounded.
#
# Sources are the panel's own Domain helpers, read directly (a Domain sub
# may not call Manager subs, t/49): subs::sound_status (the device reading
# the IO pill and the taskbar widget render), subs::sound_targets (the
# target list messages /manager/sound/targets answers from, cleaned to its
# panel-visible fields), subs::sound_channels (the controller channels
# setting the Apps pill sliders edit), and the Silence helpers
# subs::sound_house_level / sound_house_setting_level /
# sound_running_levels / sound_profiles_list (the Profiles pill's levels).
# Nothing here runs a mixer command, opens the audio engine, or changes a
# level: writing stays with the staged sound app actions (set_volume and
# set_target) through help::sound_intent_plan, and the nudge-a-volume spoken
# lane stays where it was.
#
# Boundaries: Music owns playback - what is playing, the queue, the stream
# outputs Music plays through and its effects - so those shapes decline
# here with their reason, as do the patchbay's live engine meters and plan,
# the Clock's alarm chimes and sounds (the Clock app's own settings, not
# the Sound panel's), and Stage scenes and house devices. Modes with no
# source in the panel's own reading decline the same way.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_sound_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_sound_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_sound_name_norm {
	my ($v) = @_;
	my $s = lc _guide_sound_clean($v // '');
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/^the\s+//;
	return $s;
}

# The panel's device reading (sound_status), or an empty reading when the
# machine has no mixer to read.
sub _guide_sound_status_row {
	my $status = eval { &subs::sound_status() };
	return ref $status eq 'HASH' ? $status : { ok => 0, backend => 'none', outputs => [], inputs => [] };
}

sub _guide_sound_device_label {
	my ($row) = @_;
	return '' unless ref $row eq 'HASH';
	my $name = _guide_sound_clean($row->{'name'} // '');
	$name = _guide_sound_clean($row->{'id'} // '') unless length $name;
	return $name;
}

# One target row cleaned to the fields the Sound panel shows for it. The id
# is carried for the plan layer's unique settlement; speech uses the label.
sub _guide_sound_target_row {
	my ($row) = @_;
	return undef unless ref $row eq 'HASH';
	my $label = _guide_sound_clean($row->{'label'} // '');
	$label = _guide_sound_device_label($row) unless length $label;
	my $id = $row->{'id'};
	$id = '' if !defined $id || ref $id;
	my $volume = _guide_sound_num($row->{'volume'});
	return {
		channel => _guide_sound_clean($row->{'channel'} // ''),
		kind    => _guide_sound_clean($row->{'kind'} // ''),
		id      => "$id",
		label   => $label,
		app     => _guide_sound_clean($row->{'app'} // ''),
		media   => _guide_sound_clean($row->{'media'} // ''),
		level   => _guide_sound_clean($row->{'level'} // ''),
		volume  => defined $volume ? int($volume) : undef,
		muted   => ($row->{'muted'} ? 1 : 0),
		default => ($row->{'default'} ? 1 : 0),
	};
}

# The Guide's named targets on one device (local by default), as
# subs::sound_targets lists them. An unreachable device keeps its reason.
sub _guide_sound_targets {
	my ($device) = @_;
	$device = _guide_sound_clean($device // '');
	$device = 'local' unless length $device;
	my $listing = eval { &subs::sound_targets({ device => $device }) };
	$listing = { ok => 0, supported => 0, error => 'the sound targets could not be read', targets => [] }
		unless ref $listing eq 'HASH';
	my @rows;
	foreach my $row (@{ ref $listing->{'targets'} eq 'ARRAY' ? $listing->{'targets'} : [] }) {
		my $clean = _guide_sound_target_row($row);
		push @rows, $clean if $clean;
	}
	return {
		ok        => ($listing->{'ok'} ? 1 : 0),
		supported => ($listing->{'supported'} ? 1 : 0),
		backend   => _guide_sound_clean($listing->{'backend'} // ''),
		error     => _guide_sound_clean($listing->{'error'} // ''),
		device    => _guide_sound_clean($listing->{'device'} // $device),
		targets   => \@rows,
	};
}

# The three house channels from the controller channels setting, in the
# panel's own order (music, phone, alarm alphabetical as stored keys sort).
sub _guide_sound_channels {
	my $channels = eval { &subs::sound_channels() };
	$channels = {} unless ref $channels eq 'HASH';
	my @rows;
	foreach my $name (sort keys %{$channels}) {
		my $row = $channels->{$name};
		next unless ref $row eq 'HASH';
		my $volume = _guide_sound_num($row->{'volume'});
		push @rows, {
			name   => $name,
			volume => defined $volume ? int($volume) : undef,
			muted  => ($row->{'muted'} ? 1 : 0),
		};
	}
	return \@rows;
}

# Settle a spoken name against target rows: an exact label/id/app/channel
# match wins, else a unique loose (contained) match. Returns (pick, how)
# with how 'exact', 'loose', 'ambiguous' or '' when nothing matches.
sub _guide_sound_find_target {
	my ($rows, $want) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	my $needle = _guide_sound_name_norm($want // '');
	return (undef, '') unless length $needle;
	my $key_of = sub {
		my ($row) = @_;
		return join(' ', map { _guide_sound_name_norm($_ // '') }
			($row->{'label'}, $row->{'id'}, $row->{'app'}, $row->{'media'},
			$row->{'channel'} . ' channel', $row->{'kind'}));
	};
	my @exact = grep {
		my $row = $_;
		$needle eq _guide_sound_name_norm($row->{'label'})
			|| $needle eq _guide_sound_name_norm($row->{'id'})
			|| (length $row->{'app'} && $needle eq _guide_sound_name_norm($row->{'app'}))
			|| (length $row->{'media'} && $needle eq _guide_sound_name_norm($row->{'media'}))
			|| $needle eq _guide_sound_name_norm($row->{'channel'})
			|| $needle eq _guide_sound_name_norm($row->{'channel'} . ' channel')
	} @{$rows};
	if (@exact == 1) { return ($exact[0], 'exact'); }
	if (@exact > 1)  { return (undef, 'ambiguous'); }
	my @loose = grep { index($key_of->($_), $needle) >= 0 } @{$rows};
	if (@loose == 1) { return ($loose[0], 'loose'); }
	if (@loose > 1)  { return (undef, 'ambiguous'); }
	# A spoken name can misspell the target ("podcst" for "Podcast"): compare
	# the words with the shared near-name score and trust one clear winner.
	my @near;
	foreach my $row ( @{$rows} ) {
		my $best = 0;
		foreach my $field ( $row->{'label'}, $row->{'id'}, $row->{'app'}, $row->{'media'},
			$row->{'channel'}, (($row->{'channel'} // '') . ' channel') ) {
			next unless defined $field && length $field;
			my $s = &guide_name_near_score($want // '', $field);
			$best = $s if $s > $best;
		}
		push @near, [ $row, $best ] if $best >= 0.75;
	}
	if (@near) {
		@near = sort { $b->[1] <=> $a->[1] } @near;
		return ($near[0][0], 'near')
			if scalar @near == 1 || $near[0][1] - $near[1][1] >= 0.05;
		return (undef, 'ambiguous');
	}
	return (undef, '');
}

sub _guide_sound_level_word {
	my ($level) = @_;
	my $word = lc _guide_sound_clean($level // '');
	$word = 'sound' unless length $word;
	return $word;
}

sub _guide_sound_volume_phrase {
	my ($row) = @_;
	return 'no level is showing' unless ref $row eq 'HASH' && defined $row->{'volume'};
	my $speech = $row->{'volume'} . ' percent';
	$speech .= ', muted' if $row->{'muted'};
	$speech .= ', at the ' . _guide_sound_level_word($row->{'level'}) . ' level'
		if ($row->{'kind'} // '') eq 'app' && length($row->{'level'} // '');
	return $speech;
}

sub _guide_sound_target_phrase {
	my ($row) = @_;
	my $label = _guide_sound_clean($row->{'label'} // '');
	$label = _guide_sound_clean($row->{'id'} // '') unless length $label;
	$label = 'one sound target' unless length $label;
	my $kind = lc _guide_sound_clean($row->{'kind'} // '');
	my $speech = "'" . $label . "'";
	$speech .= ' (the default output)' if $row->{'default'};
	$speech .= ' at ' . _guide_sound_volume_phrase($row);
	$speech .= '; ' . $kind . ' channel' if $kind eq 'channel';
	return $speech;
}

sub _guide_sound_device_phrase {
	my ($row, $is_default) = @_;
	my $label = _guide_sound_device_label($row);
	$label = 'an unnamed device' unless length $label;
	my $speech = "'" . $label . "'";
	$speech .= ' (the default)' if $is_default;
	$speech .= ' at ' . _guide_sound_volume_phrase($row);
	return $speech;
}

sub _guide_sound_level_parts {
	my @parts;
	my $actual = eval { &subs::sound_house_level() };
	$actual = _guide_sound_level_word($actual) if defined $actual && !ref $actual;
	my $setting = eval { &subs::sound_house_setting_level() };
	$setting = _guide_sound_level_word($setting) if defined $setting && !ref $setting;
	if (defined $actual && length $actual) {
		push @parts, 'the house level is ' . $actual;
	}
	if (defined $setting && length $setting && (!defined $actual || $setting ne $actual)) {
		push @parts, 'the house setting underneath is ' . $setting;
	}
	my $running = eval { &subs::sound_running_levels() };
	if (ref $running eq 'HASH' && ref $running->{'order'} eq 'ARRAY') {
		my $levels = ref $running->{'levels'} eq 'HASH' ? $running->{'levels'} : {};
		foreach my $app (@{ $running->{'order'} }) {
			my $level = $levels->{$app};
			next unless defined $level && !ref $level && length $level && lc $level ne 'passive';
			push @parts, _guide_sound_clean($app) . ' is holding it at ' . lc $level;
			last;
		}
	}
	return @parts;
}

sub _guide_sound_profiles {
	my $rows = eval { &subs::sound_profiles_list() };
	$rows = [] unless ref $rows eq 'ARRAY';
	my @out;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $app = _guide_sound_clean($row->{'app'} // '');
		next unless length $app;
		push @out, {
			app     => $app,
			level   => _guide_sound_level_word($row->{'level'}),
			running => ($row->{'running'} ? 1 : 0),
		};
	}
	return \@out;
}

sub _guide_sound_dropped {
	my ($mode) = @_;
	my %reason = (
		engine      => 'I do not read the audio engine\'s live meters here: the Patchbay shows them while it runs, and I do not open the engine for a spoken answer.',
		patchbay    => 'I do not read the patchbay plan or its live meters here: the Patchbay pill shows the plan and the engine\'s levels, and I do not open the engine for a spoken answer.',
		plan        => 'I do not read the patchbay plan here: the Patchbay pill edits and saves it, and the engine\'s live answer stays with the panel.',
		chime       => 'Alarm and timer chimes are the Clock app\'s own sounds, not a Sound panel setting I can read; the Clock shows each alarm\'s sound.',
		chimes      => 'Alarm and timer chimes are the Clock app\'s own sounds, not a Sound panel setting I can read; the Clock shows each alarm\'s sound.',
		alert_sound => 'Alert and alarm sounds are set per alarm in the Clock app, not as a Sound panel setting I can read.',
		alarm_sound => 'Alarm sounds are set per alarm in the Clock app, not as a Sound panel setting I can read.',
		queue       => 'The music queue is Music\'s own: music_query reads it, and this tool does not speak playback state.',
		effects     => 'Music and Studio own their effects racks; the Sound panel\'s own levels are in the profiles and channels answers here.',
		effect      => 'Music and Studio own their effects racks; the Sound panel\'s own levels are in the profiles and channels answers here.',
		playback    => 'What is playing and Music\'s stream outputs are Music\'s own: music_query reads them. The sound targets this panel itself lists are in the targets answer here.',
		now_playing => 'What is playing is Music\'s own: music_query reads it, and this tool does not speak playback state.',
	);
	return $reason{$mode};
}

# Answer one sound question. $args: mode (status, volume, output, outputs,
# targets, channels, profiles, inputs, counts), name (one named target,
# channel or app), q/search (a filter word for a list), device (the sound
# target device, local by default), count, timestamp. Returns {ok, speech}
# or {ok => 0, error}. Read-only: nothing here sets a level or a mute.
sub guide_sound_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_sound_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'status'   if $mode eq 'summary' || $mode eq 'overview' || $mode eq 'setup';
	$mode = 'volume'   if $mode eq 'level' || $mode eq 'loudness' || $mode eq 'how_loud';
	$mode = 'output'   if $mode eq 'default_output' || $mode eq 'current_output'
		|| $mode eq 'speaker' || $mode eq 'current_target' || $mode eq 'target';
	$mode = 'outputs'  if $mode eq 'devices' || $mode eq 'speakers' || $mode eq 'output_list';
	$mode = 'channels' if $mode eq 'house_channels' || $mode eq 'channel';
	$mode = 'profiles' if $mode eq 'house_level' || $mode eq 'levels' || $mode eq 'apps';
	$mode = 'inputs'   if $mode eq 'input' || $mode eq 'microphones' || $mode eq 'mics' || $mode eq 'mic';
	$mode = 'counts'   if $mode eq 'count';
	$mode = 'targets'  if $mode eq 'stream_targets' || $mode eq 'sound_targets';

	my $dropped = _guide_sound_dropped($mode);
	return { ok => 0, error => $dropped } if defined $dropped;

	my %known = map { $_ => 1 } qw(status volume output outputs targets channels profiles inputs counts);
	return { ok => 0, error => 'I could not read that sound question.' } unless $known{$mode};

	my $count = _guide_sound_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $want = _guide_sound_clean($args->{'name'} // $args->{'q'} // $args->{'search'} // '');
	my $device = _guide_sound_clean($args->{'device'} // '');

	my $status = _guide_sound_status_row();
	my @outputs = grep { ref $_ eq 'HASH' } @{ ref $status->{'outputs'} eq 'ARRAY' ? $status->{'outputs'} : [] };
	my @inputs  = grep { ref $_ eq 'HASH' } @{ ref $status->{'inputs'} eq 'ARRAY' ? $status->{'inputs'} : [] };
	my $output  = ref $status->{'output'} eq 'HASH' ? $status->{'output'} : undef;
	my $input   = ref $status->{'input'} eq 'HASH' ? $status->{'input'} : undef;
	my $backend = _guide_sound_clean($status->{'backend'} // '');

	if ($mode eq 'volume') {
		if (length $want) {
			my $channels = _guide_sound_channels();
			my ($channel) = grep { lc($_->{'name'}) eq lc $want || lc($_->{'name'} . ' channel') eq lc $want } @{$channels};
			if ($channel) {
				my $speech = 'The ' . $channel->{'name'} . ' channel is at '
					. _guide_sound_volume_phrase($channel) . '.';
				return { ok => 1, speech => $speech };
			}
			my $listing = _guide_sound_targets($device);
			if (!$listing->{'ok'}) {
				my $why = length $listing->{'error'} ? $listing->{'error'} : 'those sound targets could not be read';
				return { ok => 1, speech => 'I cannot read the volume of ' . $want . ' here: ' . $why . '.' };
			}
			my ($pick, $how) = _guide_sound_find_target($listing->{'targets'}, $want);
			return { ok => 1, speech => 'That name matches more than one sound target, so I will not guess which one you mean.' }
				if ($how // '') eq 'ambiguous';
			return { ok => 1, speech => 'No sound target on this machine matches ' . $want . '.' } unless $pick;
			return { ok => 1, speech => 'The volume of ' . _guide_sound_target_phrase($pick) . '.' };
		}
		return { ok => 1, speech => 'This machine has no sound output to read a volume from.' } unless $output;
		my $speech = 'The volume here is ' . _guide_sound_volume_phrase($output);
		my $label = _guide_sound_device_label($output);
		$speech .= ', on ' . "'" . $label . "'" if length $label;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'output') {
		return { ok => 1, speech => 'This machine has no default sound output showing.' } unless $output;
		my @parts = ('The default output is ' . _guide_sound_device_phrase($output, 1));
		push @parts, 'the default microphone is ' . _guide_sound_device_phrase($input, 1) if $input;
		return { ok => 1, speech => join('; ', @parts) . '.' };
	}

	if ($mode eq 'outputs') {
		my @pool = @outputs;
		if (length $want) {
			my $needle = _guide_sound_name_norm($want);
			@pool = grep { index(_guide_sound_name_norm(_guide_sound_device_label($_) . ' ' . ($_->{'id'} // '')), $needle) >= 0 } @pool;
		}
		return { ok => 1, speech => 'No sound output on this machine matches ' . $want . '.' }
			if length $want && !@pool;
		return { ok => 1, speech => 'This machine shows no sound outputs.' } unless @pool;
		my $default = $output;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Sound outputs (' . scalar(@pool) . '): ' . join('; ', map {
			_guide_sound_device_phrase($_, ($default && defined $_->{'id'} && defined $default->{'id'} && "$_->{'id'}" eq "$default->{'id'}"))
		} @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'inputs') {
		my @pool = @inputs;
		if (length $want) {
			my $needle = _guide_sound_name_norm($want);
			@pool = grep { index(_guide_sound_name_norm(_guide_sound_device_label($_) . ' ' . ($_->{'id'} // '')), $needle) >= 0 } @pool;
		}
		return { ok => 1, speech => 'No sound input on this machine matches ' . $want . '.' }
			if length $want && !@pool;
		return { ok => 1, speech => 'This machine shows no sound inputs.' } unless @pool;
		my $default = $input;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Sound inputs (' . scalar(@pool) . '): ' . join('; ', map {
			_guide_sound_device_phrase($_, ($default && defined $_->{'id'} && defined $default->{'id'} && "$_->{'id'}" eq "$default->{'id'}"))
		} @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'targets') {
		my $listing = _guide_sound_targets($device);
		if (!$listing->{'ok'}) {
			my $why = length $listing->{'error'} ? $listing->{'error'} : 'the sound targets could not be read';
			return { ok => 1, speech => 'I cannot list the sound targets here: ' . $why . '.' };
		}
		my @pool = @{ $listing->{'targets'} };
		if (length $want) {
			my $needle = _guide_sound_name_norm($want);
			@pool = grep {
				index(_guide_sound_name_norm(join(' ', $_->{'label'}, $_->{'id'}, $_->{'app'}, $_->{'media'}, $_->{'kind'}, $_->{'channel'})), $needle) >= 0
			} @pool;
		}
		return { ok => 1, speech => 'No sound target on this machine matches ' . $want . '.' }
			if length $want && !@pool;
		return { ok => 1, speech => 'No sound targets are showing on this machine.' } unless @pool;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Sound targets (' . scalar(@pool) . '): ' . join('; ', map { _guide_sound_target_phrase($_) } @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'channels') {
		my $channels = _guide_sound_channels();
		my @pool = @{$channels};
		if (length $want) {
			my $needle = lc _guide_sound_name_norm($want);
			@pool = grep { lc($_->{'name'}) eq $needle } @pool;
		}
		return { ok => 1, speech => 'No house channel matches ' . $want . '.' }
			if length $want && !@pool;
		return { ok => 1, speech => 'No house channels are stored.' } unless @pool;
		my $speech = 'House channels: ' . join('; ', map {
			$_->{'name'} . ' at ' . _guide_sound_volume_phrase($_)
		} @pool) . '.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'profiles') {
		my @parts = _guide_sound_level_parts();
		my $profiles = _guide_sound_profiles();
		if (@{$profiles}) {
			my @shown = @{$profiles}[0 .. (@{$profiles} < $count ? $#{$profiles} : $count - 1)];
			push @parts, 'app levels: ' . join('; ', map {
				$_->{'app'} . ' is ' . $_->{'level'} . ($_->{'running'} ? ' (running)' : '')
			} @shown);
			push @parts, (@{$profiles} - $count) . ' more' if @{$profiles} > $count;
		}
		else {
			push @parts, 'no app carries a sound profile of its own';
		}
		return { ok => 1, speech => 'Sound levels: ' . join('; ', @parts) . '.' };
	}

	if ($mode eq 'counts') {
		my $listing = _guide_sound_targets($device);
		my $target_count = $listing->{'ok'} ? scalar(@{ $listing->{'targets'} }) : 0;
		my $channels = _guide_sound_channels();
		my $muted_channels = grep { $_->{'muted'} } @{$channels};
		my $speech = scalar(@outputs) . ' sound outputs, ' . scalar(@inputs) . ' sound inputs, '
			. $target_count . ' sound targets, and ' . scalar(@{$channels}) . ' house channels'
			. ' (' . $muted_channels . ' muted)';
		$speech .= '; the default output is ' . _guide_sound_device_label($output)
			if $output && length _guide_sound_device_label($output);
		return { ok => 1, speech => $speech . '.' };
	}

	# status: the default output and microphone, the house level and the
	# house channels, summed as the panel's widget and IO pill show them.
	my @parts;
	if ($output) {
		push @parts, 'the default output is ' . _guide_sound_device_phrase($output, 1);
	}
	elsif ($backend eq 'none' || !$status->{'ok'}) {
		push @parts, 'no sound backend is showing on this machine';
	}
	else {
		push @parts, 'no default output is showing';
	}
	push @parts, 'the default microphone is ' . _guide_sound_device_phrase($input, 1) if $input;
	push @parts, _guide_sound_level_parts();
	my $channels = _guide_sound_channels();
	if (@{$channels}) {
		push @parts, 'house channels: ' . join(', ', map {
			$_->{'name'} . ' ' . (defined $_->{'volume'} ? $_->{'volume'} . ' percent' : 'no level')
				. ($_->{'muted'} ? ', muted' : '')
		} @{$channels});
	}
	return { ok => 1, speech => 'Sound: ' . join('; ', @parts) . '.' };
}

1;
