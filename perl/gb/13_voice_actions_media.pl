package gb;
use strict;
use warnings;
no warnings 'once';

# Wave 3 app actions: music/video transport, gallery, the studio and Stage. Same shape
# as the entries in perl/gb/03_engines_and_tools.pl: an app whose help topic
# names it, a "do" the model may pick, a real route that answers JSON, the exact
# parameters that route reads, and a speech sub that reads only that JSON. A
# write carries a confirm, because the bridge proposes it before anything runs.
#
# The spoken media resolver calls these actions through the same bridge, so a
# read answers now and a write is held for the next "yes". Every route here
# answers JSON: the gallery's sort and archive switches have voice_* JSON
# twins beside their page routes, and the studio's last song has its own read.

push @gb::app_actions_fallback, (

	# ---- Music -----------------------------------------------------------
	{
		app => 'music', do => 'now_playing', kind => 'read',
		method => 'get', route => '/manager/music/transport_state',
		params => {},
		desc => 'say what the music player is playing right now',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $title = $d->{'title'} // '';
			if (!length $title && length($d->{'file'} // '')) {
				$title = $d->{'file'};
				$title =~ s{.*/}{};
				$title =~ s/\.[^.]*\z//;
				$title = &subs::format_name($title) if length $title;
			}
			return 'Nothing is playing right now.' unless length $title;
			my $artist = $d->{'artist'} // '';
			my $album = $d->{'album'} // '';
			my $say = ($d->{'playing'} ? 'Playing ' : 'Paused on ') . $title;
			$say .= ' by ' . $artist if length $artist;
			$say .= ' from ' . $album if length $album;
			return $say . '.';
		},
	},
	{
		app => 'music', do => 'queue_next', kind => 'read',
		method => 'get', route => '/manager/music/remote_queue',
		params => {},
		desc => 'say what comes next in the music queue',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $songs = (ref $d->{'songs'} eq 'ARRAY') ? $d->{'songs'} : [];
			return 'There is nothing queued.' unless @{$songs};
			my ($at) = grep { ref $songs->[$_] eq 'HASH' && $songs->[$_]->{'current'} } 0 .. $#{$songs};
			return 'I cannot tell which track is playing.' unless defined $at;
			my $next = $songs->[$at + 1];
			return 'Nothing is queued after this track.' unless ref $next eq 'HASH';
			my $title = $next->{'title'} // '';
			$title = $next->{'file'} // '' unless length $title;
			return 'Nothing is queued after this track.' unless length $title;
			my $artist = $next->{'artist'} // '';
			my $say = 'Next in the queue is ' . $title;
			$say .= ' by ' . $artist if length $artist;
			return $say . '.';
		},
	},
	{
		app => 'music', do => 'subtitles', kind => 'write',
		method => 'post', route => '/manager/music/remote_setting',
		params => {
			setting => 'subtitles (the playback setting to write)',
			value => 'showing to show subtitles, hidden to hide them',
		},
		required => { setting => 'the setting to change', value => 'whether the subtitles show or hide' },
		confirm => 'I can change the subtitles. Confirm it and I will.',
		desc => 'turn the film subtitles on or off',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			return (($p->{'value'} // '') eq 'showing')
				? 'The subtitles are on.'
				: 'The subtitles are off.';
		},
	},
	{
		app => 'music', do => 'normalize', kind => 'write',
		method => 'post', route => '/manager/music/remote_setting',
		params => {
			setting => 'normalize (the playback setting to write)',
			value => 'mild evens out quiet and loud tracks, off leaves them alone',
		},
		required => { setting => 'the setting to change', value => 'off, or a level such as mild' },
		confirm => 'I can change the volume normalization. Confirm it and I will.',
		desc => 'make quiet and loud tracks play at a similar level',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			return (($p->{'value'} // '') ne 'off')
				? 'I even out the loud and quiet songs now.'
				: 'The tracks play at their own level again.';
		},
	},
	{
		app => 'music', do => 'fullscreen', kind => 'write',
		method => 'post', route => '/manager/music/fullscreen',
		params => { value => '1 to fill the screen, 0 to come back to the window' },
		required => { value => 'whether fullscreen goes on or off' },
		confirm => 'I can change the picture to fullscreen. Confirm it and I will.',
		desc => 'fill the screen with the picture, or bring it back to its window',
		verify => {
			do => 'now_playing',
			field => 'fullscreen',
			equals => '$value',
			miss => 'the picture did not change',
		},
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			return (($p->{'value'} // '') =~ /^(?:1|on|true)$/i)
				? 'The picture fills the screen.'
				: 'The picture is back in its window.';
		},
	},
	{
		app => 'music', do => 'output', kind => 'write',
		method => 'post', route => '/manager/music/remote_output',
		params => { output => 'the output key the Music output list names (a room, the server, or me)' },
		required => { output => 'the speaker or room to play through' },
		confirm => 'I can send the music to that speaker. Confirm it and I will.',
		desc => 'play the music through a chosen speaker or room',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $output = $p->{'output'} // '';
			return length $output
				? 'The music plays through ' . $output . ' now.'
				: 'The music plays through the chosen output.';
		},
	},
	{
		app => 'music', do => 'theatre', kind => 'write',
		method => 'post', route => '/manager/music/theatre',
		params => {
			value => 'on to enter the theatre, off to bring the picture back to its window',
		},
		required => { value => 'whether the theatre goes on or off' },
		confirm => 'I can change the theatre. Confirm it and I will.',
		desc => 'switch the Music picture to the theatre, or bring it back to its window',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			return (($p->{'value'} // '') =~ /^(?:1|on|true)$/i)
				? 'The picture fills the theatre.'
				: 'The picture is back in its window.';
		},
	},
	{
		app => 'music', do => 'video_enhance', kind => 'write',
		method => 'post', route => '/manager/music/video_enhance',
		params => {
			preset => 'off, clean, hd or cinema (optional)',
			quality => '720p, 1080p, 2160p or 4320p (optional)',
		},
		required => {},
		confirm => 'I can change the video enhancement. Confirm it and I will.',
		desc => 'choose the video enhancement preset or the picture quality, keeping the other video settings',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $preset = $p->{'preset'} // '';
			my $quality = $p->{'quality'} // '';
			unless (length $preset || length $quality) {
				$preset = $d->{'preset'} // '';
				$quality = $d->{'quality'} // '';
			}
			my @said;
			push @said, 'The picture enhancement is ' . $preset . '.' if length $preset;
			push @said, 'The picture quality is ' . $quality . '.' if length $quality;
			return @said ? join(' ', @said) : 'I changed the video setting.';
		},
	},
	{
		app => 'music', do => 'equalizer', kind => 'write',
		method => 'post', route => '/manager/music/equalizer',
		params => {
			preset => 'flat, rock, pop, jazz, classical, vocal or bass (optional)',
			band => 'the band to change, from 31 to 16000 hertz (optional, with gain)',
			gain => 'the decibels to add to that band, -12 to +12 (optional, with band)',
		},
		required => {},
		confirm => 'I can change the equalizer. Confirm it and I will.',
		desc => 'choose an equalizer preset, or boost or cut one of its bands',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $preset = $d->{'preset'} // $p->{'preset'} // '';
			my $band = $d->{'band'} // $p->{'band'} // '';
			my $gain = $p->{'gain'} // '';
			return 'The equalizer is ' . $preset . '.' if length $preset && $preset ne 'custom';
			return 'I changed the ' . $band . ' hertz band by ' . $gain . ' decibels.' if length $band;
			return 'I changed the equalizer.';
		},
	},

	# ---- Sound -----------------------------------------------------------
	{
		app => 'sound', do => 'set_target', kind => 'write',
		method => 'post', route => '/manager/sound/target',
		params => {
			device  => 'this machine, or the phone when the Guide runs there (optional)',
			channel => 'master, music, phone or alarm (optional; default master)',
			kind    => 'master, channel, app, playback, recording, sink or source (optional)',
			id      => 'the app name, stream number or device name (optional)',
			volume  => 'the level to set, 0 to 100 (optional)',
			delta   => 'how far to turn it, for example -10 (optional)',
			muted   => '1 to mute, 0 to unmute (optional)',
			level   => 'for an app: passive, sound, quiet, mute or silence (optional)',
		},
		required => {},
		confirm => 'I can change the volume. Confirm it and I will.',
		desc => 'turn the volume down or up, set a level, or mute, on this machine or a named channel, app or stream',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'I could not change the volume.' unless $d->{'ok'};
			my $changed = (ref $d->{'changed'} eq 'HASH') ? $d->{'changed'} : {};
			my $target = $changed->{'label'} // $changed->{'channel'} // $changed->{'id'} // '';
			$target = '' unless defined $target;
			my $what = length $target ? ('The ' . $target) : 'The volume';
			if (defined $changed->{'muted'} && $changed->{'muted'} ne '') {
				my $muted = $changed->{'muted'};
				$muted = 0 if $muted =~ /^(?:0|false|off|no)$/i;
				return $what . ($muted ? ' is muted.' : ' is not muted.');
			}
			if (defined $changed->{'level'} && $changed->{'level'} ne '') {
				return $what . ' level is ' . $changed->{'level'} . '.';
			}
			if (defined $changed->{'volume'} && $changed->{'volume'} ne '') {
				return $what . ' volume is ' . $changed->{'volume'} . ' percent.';
			}
			return 'The volume is set.';
		},
	},

	# ---- Gallery ---------------------------------------------------------
	{
		app => 'gallery', do => 'sort', kind => 'write',
		method => 'post', route => '/manager/gallery/voice_sort',
		params => { sort => 'asc for oldest first, desc for newest first, timestamp optional' },
		required => { sort => 'whether the photos are oldest or newest first' },
		confirm => 'I can change the gallery order. Confirm it and I will.',
		desc => 'show the gallery oldest first or newest first',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $sort = $d->{'sort'} // $p->{'sort'} // '';
			return 'The gallery shows the oldest photos first.' if $sort eq 'asc';
			return 'The gallery shows the newest photos first.';
		},
	},
	{
		app => 'gallery', do => 'archive', kind => 'write',
		method => 'post', route => '/manager/gallery/voice_archive',
		params => { status => 'on to look on the archive drive, off to leave it out, timestamp optional' },
		required => { status => 'whether the archive drive is included' },
		confirm => 'I can change whether the gallery looks on the archive drive. Confirm it and I will.',
		desc => 'include the archive drive when a photo is not on this machine',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $status = $d->{'archive'} // $p->{'status'} // '';
			return (($status // '') eq 'off')
				? 'The gallery leaves the archive drive out.'
				: 'The gallery looks on the archive drive too.';
		},
	},

	# ---- Studio ----------------------------------------------------------
	{
		app => 'studio', do => 'last_song', kind => 'read',
		method => 'get', route => '/manager/studio/last_song',
		params => {},
		desc => 'name the studio song that was open last',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $name = $d->{'name'} // '';
			$name = $d->{'app'} // '' unless length $name;
			return 'There is no last song yet.' unless length $name;
			return 'Your last song is ' . $name . '.';
		},
	},
	{
		app => 'studio', do => 'latency', kind => 'write',
		method => 'post', route => '/manager/studio/latency',
		params => { backend => 'the audio backend to measure: alsa, pipewire or jack' },
		required => { backend => 'the audio backend to measure' },
		confirm => 'I can measure the studio latency. Confirm it and I will.',
		desc => 'measure the studio round-trip latency on the audio engine',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'The studio could not measure its latency.' unless $d->{'ok'};
			my $ms = $d->{'ms'};
			return 'The studio measured its latency.'
				unless defined $ms && $ms =~ /^\d+(?:\.\d+)?$/;
			my $backend = $d->{'backend'} // '';
			my $say = 'The studio latency is ' . sprintf('%.1f', $ms) . ' milliseconds';
			$say .= ' on ' . $backend if length $backend;
			my $device = $d->{'device'} // '';
			$say .= ' (' . $device . ')' if length $device;
			return $say . '.';
		},
	},
	{
		app => 'music', do => 'outputs', kind => 'read',
		method => 'get', route => '/manager/music/remote_outputs',
		params => {},
		desc => 'list the speakers and rooms the music can play through',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $outputs = (ref $d->{'outputs'} eq 'ARRAY') ? $d->{'outputs'} : [];
			return 'There is nowhere to send the music yet.' unless @{$outputs};
			my @on = map { $_->{'label'} // $_->{'key'} } grep { ref $_ eq 'HASH' } @{$outputs};
			return 'The music can play through ' . join(', ', @on) . '.';
		},
	},
	{
		app => 'music', do => 'effects', kind => 'read',
		method => 'get', route => '/manager/music/remote_effects',
		params => {},
		desc => 'read the Music audio-effects rack: the effect catalogue and the effects already in the rack',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $rack = (ref $d->{'rack'} eq 'ARRAY') ? $d->{'rack'} : [];
			my $palette = (ref $d->{'palette'} eq 'ARRAY') ? $d->{'palette'} : [];
			my $effects = (ref $d->{'effects'} eq 'HASH') ? $d->{'effects'} : {};
			unless (@{$rack}) {
				return 'The audio-effects rack is empty.'
					. (@{$palette} ? ' I can add ' . join(', ', @{$palette}) . '.' : '');
			}
			my @named;
			foreach my $insert ( @{$rack} ) {
				next unless ref $insert eq 'HASH';
				my $name = $insert->{'name'} // 'an effect';
				my $label = (ref $effects->{$name} eq 'HASH' && length($effects->{$name}{'label'} // ''))
					? $effects->{$name}{'label'} : $name;
				push @named, $label . ($insert->{'bypass'} ? ' (bypassed)' : '');
			}
			return 'The audio rack has ' . join(', ', @named) . '.';
		},
	},
	{
		app => 'music', do => 'effect', kind => 'write',
		method => 'post', route => '/manager/music/remote_effect',
		params => {
			mode => 'add, set, bypass or remove',
			name => 'the effect, by its label or wire name (or use index)',
			index => 'the effect\'s 1-based position in the rack, instead of name',
			control => 'for set: the control\'s label or wire name',
			value => 'for set: 0 to 100 for a slider, or the dropdown option\'s index',
			bypass => 'for bypass: 1 to bypass, 0 to play it again, empty to toggle',
		},
		required => { mode => 'what to do (add, set, bypass or remove)' },
		confirm => 'I can change the Music audio-effects rack. Confirm it and I will.',
		desc => 'change the Music audio-effects rack: add an effect, set one of its controls, bypass or un-bypass it, or remove it',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $p = (ref $_[1] eq 'HASH') ? $_[1] : {};
			return 'I could not change the audio effects.' unless $d->{'ok'};
			my $mode = $d->{'mode'} // $p->{'mode'} // '';
			my $name = $d->{'name'} // $p->{'name'} // $p->{'effect'} // 'that effect';
			return 'I added ' . $name . ' to the audio effects.' if $mode eq 'add';
			return 'I removed ' . $name . ' from the audio effects.' if $mode eq 'remove';
			if ($mode eq 'bypass') {
				return $d->{'bypass'}
					? 'The ' . $name . ' is bypassed.'
					: 'The ' . $name . ' plays again.';
			}
			if ($mode eq 'set') {
				my $control = $d->{'control'} // $p->{'control'} // '';
				my $value = $d->{'value'} // $p->{'value'} // '';
				return 'I set ' . $name . (length $control ? ' ' . $control : '') . ' to ' . $value . '.';
			}
			return 'I changed the audio effects.';
		},
	},

	# ---- Stage -----------------------------------------------------------
	{
		app => 'stage', do => 'run_scene', kind => 'write',
		method => 'post', route => '/manager/stage/run',
		params => {
			scene => 'the scene to run, for example watch_movie or music_in_the_kitchen',
			room => 'the room the scene is for, optional',
			mode => 'the room mode: movie, music or party (optional; default movie)',
			requested => 'the content overlay: action or dialogue (optional)',
			music_query => 'a track, artist, album or show the scene should play (optional)',
			machine => 'the machine whose music library to search, in the person\'s words (optional)',
			force => '1 to run even when the house policy would defer it (optional)',
			late_night => '1 when it is late and the night cap applies (optional)',
		},
		required => {},
		confirm => 'I can run that scene. Confirm it and I will.',
		desc => 'run a Stage scene, setting its room mode and playing the scene\'s music on the named machine',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $scene = $d->{'scene'} // $p->{'scene'} // '';
			my $room = $d->{'room'} // $p->{'room'} // '';
			my $say = 'I ran ' . (length $scene ? &subs::format_name($scene) : 'the scene');
			$say .= ' in the ' . &subs::format_name($room) if length $room;
			my $mode = (ref $d->{'mode'} eq 'HASH') ? $d->{'mode'} : {};
			if ($mode->{'blocked'}) {
				$say .= ', but the house is blocking sound right now';
			}
			elsif ($mode->{'deferred'}) {
				$say .= ', but a call is holding the sound';
			}
			elsif (defined $mode->{'volume'}) {
				$say .= ' at ' . $mode->{'volume'};
			}
			$say .= '.';
			if (ref $d->{'music'} eq 'HASH') {
				my $music = $d->{'music'};
				my $speech = $music->{'speech'} // '';
				$speech =~ s/\s+$//g;
				if ($music->{'ok'}) {
					$say .= ' ' . $speech if length $speech;
				}
				else {
					$say .= ' The music could not be played';
					$say .= ': ' . $speech if length $speech;
					$say .= '.';
				}
			}
			return $say;
		},
	},
	{
		app => 'stage', do => 'show_go', kind => 'write',
		method => 'post', route => '/manager/stage/show/go',
		params => {
			show => 'the show to advance, by its name',
		},
		required => { show => 'the show to advance' },
		confirm => "I can run the show's next cue. Confirm it and I will.",
		desc => 'run the next cue of a Stage show (GO)',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $say = $d->{'speech'} // '';
			$say =~ s/\s+$//g;
			unless (length $say) {
				my $show = $d->{'show'} // $p->{'show'} // '';
				if ($d->{'ok'}) {
					$say = length $show ? 'I ran the next cue of ' . &subs::format_name($show) : 'I ran the next cue.';
				}
				else {
					$say = $d->{'error'} // 'I could not run that show.';
				}
			}
			$say .= '.' unless $say =~ /[.!?]$/;
			return $say;
		},
	},
	{
		app => 'stage', do => 'show_back', kind => 'write',
		method => 'post', route => '/manager/stage/show/back',
		params => {
			show => 'the show to step back, by its name',
		},
		required => { show => 'the show to step back' },
		confirm => 'I can step the show back one cue. Confirm it and I will.',
		desc => 'step back to the previous cue of a Stage show',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $say = $d->{'speech'} // '';
			$say =~ s/\s+$//g;
			unless (length $say) {
				my $show = $d->{'show'} // $p->{'show'} // '';
				if ($d->{'ok'}) {
					$say = length $show ? 'I stepped ' . &subs::format_name($show) . ' back one cue.' : 'I stepped the show back one cue.';
				}
				else {
					$say = $d->{'error'} // 'I could not step that show back.';
				}
			}
			$say .= '.' unless $say =~ /[.!?]$/;
			return $say;
		},
	},

	# ---- Marker ----------------------------------------------------------
	{
		app => 'marker', do => 'ai_edit', kind => 'write',
		method => 'post', route => '/manager/marker/ai/ask',
		params => {
			prompt => 'the words for the change, for example make it sunny or add a beard',
			strength => 'how much to change, 5 to 95 (optional; default 65)',
		},
		required => { prompt => 'the change to ask the AI for' },
		confirm => 'I can ask Marker to change the open drawing with AI. Confirm it and I will.',
		desc => 'change the open drawing with the image AI, using the worded request',
		speech => sub {
			return 'I asked Marker to change the drawing.';
		},
	},

	# ---- Office ----------------------------------------------------------
	{
		app => 'office_app', do => 'documents', kind => 'read',
		method => 'get', route => '/manager/office_app/documents',
		params => {
			kind => 'writer, sheet or slides, optional',
		},
		desc => 'list the house Office documents, optionally of one kind',
		speech => sub {
			my ($d) = @_;
			my $docs = (ref $d->{'documents'} eq 'ARRAY') ? $d->{'documents'} : [];
			my $n = scalar @{$docs};
			return 'There are no saved Office documents.' unless $n;
			my @names;
			foreach my $doc ( @{$docs} ) {
				last if @names >= 3;
				next unless ref $doc eq 'HASH';
				my $title = $doc->{'title'} // '';
				push @names, $title if length $title;
			}
			my $say = ucfirst($n . ' saved Office document' . ($n == 1 ? '' : 's'));
			$say .= ': ' . join(', ', @names) if @names;
			return $say . '.';
		},
	},
	{
		app => 'office_app', do => 'variables', kind => 'read',
		method => 'get', route => '/manager/office_app/variables',
		params => {
			uuid => 'the document uuid',
		},
		required => { uuid => 'the document to read' },
		desc => 'read the variables a document can resolve, to fill a template',
		speech => sub {
			my ($d) = @_;
			my $list = (ref $d->{'variables'} eq 'ARRAY') ? $d->{'variables'} : [];
			my $n = scalar @{$list};
			return 'That document has no variables I can fill.' unless $n;
			return 'I can fill ' . $n . ' variable' . ($n == 1 ? '' : 's') . ' in that document.';
		},
	},
	{
		app => 'office_app', do => 'document', kind => 'read',
		method => 'get', route => '/manager/office_app/document',
		params => {
			uuid => 'the document uuid',
		},
		required => { uuid => 'the document to read' },
		desc => 'read one house Office document by its uuid',
		speech => sub {
			my ($d) = @_;
			my $doc = (ref $d->{'document'} eq 'HASH') ? $d->{'document'} : {};
			my $kind = $doc->{'kind'} // '';
			my %word = (writer => 'document', sheet => 'spreadsheet', slides => 'presentation');
			my $title = $doc->{'title'} // '';
			my $say = 'That is the ' . ($word{$kind} || 'Office document');
			$say .= ' "' . $title . '"' if length $title;
			my $v = $doc->{'version'};
			$say .= ' at version ' . $v if defined $v && length "$v";
			return $say . '.';
		},
	},
	{
		app => 'office_app', do => 'create', kind => 'write',
		method => 'post', route => '/manager/office_app/document',
		params => {
			kind => 'writer, sheet or slides',
			title => 'the document title, optional',
		},
		required => { kind => 'the kind of document (writer, sheet or slides)' },
		confirm => 'I can create that Office document. Confirm it and I will.',
		desc => 'create a blank house Office document as a writer page, spreadsheet or presentation',
		verify => {
			do => 'document',
			field => 'document.uuid',
			equals => '$result.uuid',
			miss => 'the document was not created',
			read_params => { uuid => '$result.uuid' },
		},
		speech => sub {
			my ($d, $p) = @_;
			my $kind = (ref $p eq 'HASH') ? ($p->{'kind'} // '') : '';
			my %word = (writer => 'document', sheet => 'spreadsheet', slides => 'presentation');
			return 'Created the ' . ($word{$kind} || 'Office document') . '.';
		},
	},
	{
		app => 'office_app', do => 'import', kind => 'write',
		method => 'post', route => '/manager/office_app/import',
		params => {
			file => 'the CSV or TSV file path',
			format => 'csv or tsv, optional',
			title => 'the document title, optional',
		},
		required => { file => 'the file to import' },
		confirm => 'I can import that file into Office. Confirm it and I will.',
		desc => 'import a CSV or TSV file as a house spreadsheet document',
		verify => {
			do => 'document',
			field => 'document.uuid',
			equals => '$result.uuid',
			miss => 'the imported document was not stored',
			read_params => { uuid => '$result.uuid' },
		},
		speech => sub {
			my ($d) = @_;
			my $n = 0 + ($d->{'rows'} // 0);
			return 'Imported the spreadsheet' . ($n ? ' with ' . $n . ' row' . ($n == 1 ? '' : 's') : '') . '.';
		},
	},
	{
		app => 'office_app', do => 'export', kind => 'write',
		method => 'post', route => '/manager/office_app/export',
		params => {
			uuid => 'the spreadsheet document uuid',
			format => 'csv or tsv, optional',
		},
		required => { uuid => 'the spreadsheet document to export' },
		confirm => 'I can export that spreadsheet. Confirm it and I will.',
		desc => 'export a spreadsheet document as CSV or TSV text',
		verify => {
			do => 'document',
			field => 'document.kind',
			equals => 'sheet',
			miss => 'the spreadsheet could not be read back',
			read_params => { uuid => '$result.uuid' },
		},
		speech => sub {
			my ($d) = @_;
			my $name = $d->{'filename'} // '';
			$name = 'the spreadsheet' unless length $name;
			return 'Exported ' . $name . '.';
		},
	},

);

# This is the last app-action part, so the fallback rows are complete here. Build
# the runtime registry: the loader reads the generated static data and merges the
# speech coderefs, falling back to these rows when the generated file is absent.
require './perl/gb/14_app_actions_registry.pl';

1;
