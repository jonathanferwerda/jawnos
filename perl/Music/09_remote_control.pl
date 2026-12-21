package Manager;

# Remote Music control: one machine tells another machine's Music app what to
# do. Three callers share these routes - the Sound taskbar widget, the Music
# window's own remote panel, and a relayed command that arrives with remoted=yes
# and runs here.
#
# The command is never source. The peer's browser owns the only table of
# instructions it will run (public/js/manager/websocket/00_console_router.js), and
# this file only names an entry in it. That keeps a relayed string from becoming
# code on the far side.

use strict;
use warnings;
no warnings 'uninitialized';
use feature 'signatures';

use Mojo::JSON qw(decode_json encode_json);
use File::Basename qw(basename);

# The peers a person may control: every active machine but this one and the
# server. A server has no browser, so it has no Music app to command; the
# synthetic 'me' row is the picker's, not a peer.
sub music_remote_machines {
	my $rows = &subs::remote_machine_lister({ self => 'no' }) || [];
	my $me = &subs::signatorial_designer();
	my (@out, %seen);
	foreach my $rm ( @{$rows} ) {
		next if (($rm->{'hostname'} || '') eq 'me' && ($rm->{'ip'} || '') eq '127.0.0.1');
		next if $me && (($rm->{'signatorial'} || '') eq $me);
		next if (($rm->{'device'} || '') eq 'server');
		next unless (($rm->{'connection'} || '') eq 'active');
		my $uuid = $rm->{'uuid'} || '';
		next unless length $uuid && !$seen{$uuid}++;
		push @out, {
			uuid => $uuid,
			label => &subs::device_hostname_better($rm->{'hostname'}, '', $rm->{'fqdn'}) || $rm->{'hostname'} || $uuid,
			hostname => ($rm->{'hostname'} || ''),
			device => ($rm->{'device'} || '')
		};
	}
	return \@out;
}

# The row a saved target names. A machine that has gone offline is not a
# target any more: a command would be a silent loss, so the answer says so.
sub music_remote_row($uuid) {
	return unless defined $uuid && length $uuid && $uuid ne 'local';
	return &subs::db_query('select * from remote_machines where uuid=? and connection=?', $uuid, 'active')->hashes->[0];
}

# The two pickers, in one answer. The Music window's target and the taskbar
# widget's target are deliberately separate: choosing a machine in the widget
# must not turn the Music window into its controller, and the other way round.
sub music_remote_picker {
	my $target = &subs::setting_grabber({ app => 'music', setting => 'remote_target' }) || '';
	my $widget_target = &subs::setting_grabber({ app => 'music', setting => 'widget_target' }) || '';
	# The panel's local chip is written as empty now; an older save of the chip
	# itself must not read back as a machine named 'local'.
	$target = '' if $target eq 'local';
	$widget_target = '' if $widget_target eq 'local';
	return {
		ok => 1,
		machines => &music_remote_machines(),
		target => $target,
		widget_target => $widget_target
	};
}

# The player cache is written by the browser that is playing, so it is the only
# truth about a machine whose app is not on this screen. A missing cache reads
# as paused, not as an error: a machine whose Music app never opened answers the
# same shape as one that is stopped.
sub music_transport_state {
	my $player = &subs::cache_get({ app => 'music', context => 'player' }) || {};
	my $file = $player->{'file'} || '';
	# The browser that plays writes the track's display title beside the file,
	# so a controller names the track the same way this machine does. An older
	# cache has only the file, which is read back as before.
	my $title = $player->{'title'} || '';
	if (!length $title) {
		$title = $file ? basename($file) : '';
		$title =~ s/\.[^.\/]+$// if length $title;
		$title = &subs::format_name($title) if length $title;
	}
	my $duration = $player->{'duration'};
	$duration = 0 unless defined $duration && $duration =~ /^\d+(?:\.\d+)?$/;
	# A level the peer never wrote is not a level: null lets a controller show
	# its own bar until the peer's player has saved one.
	my $volume = $player->{'volume'};
	$volume = undef unless defined $volume && $volume =~ /^-?\d+(?:\.\d+)?$/;
	return {
		ok => 1,
		playing => ($player->{'state'} ? 1 : 0),
		file => $file,
		key => ($player->{'key'} || ''),
		title => $title,
		artist => ($player->{'artist'} || ''),
		album => ($player->{'album'} || ''),
		# the file's own origin: a remoted library's track is on that peer, so a
		# controller's seek preview asks the peer that holds it
		remote_uuid => ($player->{'remote_uuid'} || ''),
		# whether the peer's player has a picture, so a controller can offer a
		# seek preview without holding the file itself
		type => ($player->{'type'} || ''),
		currentTime => ($player->{'currentTime'} || 0),
		duration => ($duration + 0),
		volume => (defined $volume ? $volume + 0 : undef),
		muted => ($player->{'muted'} ? 1 : 0),
		# Prefer the live state when the page reports it: the saved intent can
		# say "windowed" before the browser has actually left fullscreen.
		fullscreen => (defined $player->{'fullscreen_live'} ? $player->{'fullscreen_live'} : $player->{'fullscreen'}) ? 1 : 0
	};
}

# The peer's browser is the only place a command can act. play_files carries its
# queue as an array, so the router receives data rather than source text.
sub music_transport_local($action, $opts = {}) {
	$action = '' unless defined $action;
	$action = lc $action;
	return 0 unless $action =~ /^(?:play|pause|resume|toggle|next|prev|stop|open|seek_percent|seek_time|chapter_next|chapter_prev|play_files|play_track|volume|mute|fullscreen)$/;
	if ($action eq 'play_files') {
		my $files = $opts->{'files'};
		return 0 unless ref $files eq 'ARRAY' && scalar @{$files};
		&Websocket::send('server', {
			console => &Websocket::console_command(
				'musicPlayFiles',
				$files,
				$opts->{'same_order'} ? 1 : 0,
				($opts->{'key'} || ''),
				($opts->{'remote_uuid'} || '')
			)
		});
		return 1;
	}
	# Volume is the controlled player's own level, the same one its slider
	# writes: clamp it here so a caller cannot hand the peer a wild value.
	if ($action eq 'volume') {
		my $level = $opts->{'value'};
		return 0 unless defined $level && $level =~ /^-?\d+(?:\.\d+)?$/;
		$level = 0 if $level < 0;
		$level = 1 if $level > 1;
		&Websocket::send('server', { console => &Websocket::console_command('musicVolumeSet', $level + 0) });
		return 1;
	}
	# A track press starts one file in the controlled machine's own queue. The
	# list is not replaced, so the tracks already played stay above it.
	if ($action eq 'play_track') {
		my $file = $opts->{'file'};
		return 0 unless defined $file && length $file;
		# The controller's queue rides along: when the host's own queue does not
		# hold this row (its window was closed or showing another list), the host
		# opens this queue at the row instead of a one-track list that stops
		# when the row ends.
		my $files = (ref $opts->{'files'} eq 'ARRAY') ? $opts->{'files'} : [];
		&Websocket::send('server', {
			console => &Websocket::console_command(
				'musicPlayTrack',
				$file,
				$files,
				($opts->{'same_order'} ? 1 : 0),
				($opts->{'remote_uuid'} || '')
			)
		});
		return 1;
	}
	# Mute keeps the level for the next play, so it is a switch of its own, not a
	# volume of zero. Only 0 or 1 crosses.
	if ($action eq 'mute') {
		my $on = $opts->{'value'};
		return 0 unless defined $on && $on =~ /^(?:0|1)$/;
		&Websocket::send('server', { console => &Websocket::console_command('musicMuteSet', $on + 0) });
		return 1;
	}
	# The controlled window's own big picture. The command arrives with no press
	# behind it, so the host puts up its full-screen dress and asks its desktop
	# shell for the trusted click that makes it the real top layer; a browser
	# keeps the dress until the next press, exactly as a reload restore does.
	if ($action eq 'fullscreen') {
		my $on = $opts->{'value'};
		return 0 unless defined $on && $on =~ /^(?:0|1|on|off|true|false)$/i;
		my $want = ($on =~ /^(?:1|on|true)$/i) ? 1 : 0;
		&Websocket::send('server', { console => &Websocket::console_command('musicFullscreenSet', $want) });
		return 1;
	}
	# An absolute time seek is the browser's own clock, the same one its seek
	# press writes. A negative or non-numeric time never crosses.
	if ($action eq 'seek_time') {
		my $time = $opts->{'time'};
		return 0 unless defined $time && $time =~ /^-?\d+(?:\.\d+)?$/ && $time >= 0;
		&Websocket::send('server', {
			console => &Websocket::console_command('musicTransportLocal', 'seek_time', $time + 0)
		});
		return 1;
	}
	my @args = ($action);
	push @args, ($opts->{'percent'} + 0) if $action eq 'seek_percent' && defined $opts->{'percent'};
	&Websocket::send('server', { console => &Websocket::console_command('musicTransportLocal', @args) });
	return 1;
}

# The settings a controller may change on the machine it is controlling. A
# whitelist, not a filter: `library` may be moved to this machine's own library
# or to an active peer (the controlled player then relays that remoted
# library), while `remote_target` is left out so a host cannot be made to
# control a third machine.
my %music_remote_setting = map { $_ => 1 } qw(normalize video equalizer subtitles library crossfade);

sub music_remote_setting_write($setting, $value) {
	return 0 unless defined $setting && $music_remote_setting{$setting};
	my $clean = defined $value ? $value : '';
	# The library may be moved to this machine's own library or to another
	# reachable peer. It is not arbitrary text: the peer is the machine the
	# controlled player will relay the tracks from.
	if ($setting eq 'library') {
		$clean = 'local' unless length $clean;
		return 0 unless $clean =~ /^(?:local|none)$/ || &music_remote_row($clean);
	}
	# the audio overlap is a number of seconds, and a controller cannot hand
	# the player a wild one
	if ($setting eq 'crossfade') {
		return 0 unless $clean =~ /^\d+(?:\.\d+)?$/;
		$clean = 12 if $clean > 12;
	}
	&subs::setting_setter({ app => 'music', setting => $setting, value => $clean });
	&Websocket::send('server', {
		console => &Websocket::console_command('musicSettingApply', $setting, $clean)
	});
	return 1;
}

# ---- the Music audio-effects rack ------------------------------------------
#
# The rack is the `music` app's `audio_fx` setting: a JSON array of
# { name, bypass, values } where each value is the contract's 0..100 slider or
# dropdown index. The browser maps those numbers to the engine's natural units
# (musicAudioFxValue), so a controller, the Guide and the window all speak the
# same numbers and the engine's own unit is never stored here. The catalogue is
# the shared Studio audio-effect contract ($gb::studio->{'effects'}), the same
# list the Music window ships as window.jawnos_music_audio_effects.
sub music_audio_fx_catalogue {
	my $studio = $gb::studio || {};
	my $effects = (ref $studio->{'effects'} eq 'HASH') ? $studio->{'effects'} : {};
	my $palette = (ref $studio->{'palette'} eq 'ARRAY') ? $studio->{'palette'} : [ sort keys %{$effects} ];
	my (%out, @names);
	foreach my $name ( @{$palette} ) {
		next unless defined $name && length $name && $effects->{$name};
		# The browser-only Stereo Widener needs the L/R pair the engine's mono
		# insert chain does not hold, so the engine rack cannot take it.
		next if $name eq 'stereowidener';
		push @names, $name;
		my $def = $effects->{$name};
		my @controls;
		foreach my $control ( @{ $def->{'controls'} || [] } ) {
			next unless ref $control eq 'HASH' && defined $control->{'control'};
			my %row = (
				control => $control->{'control'},
				label => ($control->{'label'} || $control->{'control'})
			);
			$row{'options'} = $control->{'options'} if ref $control->{'options'} eq 'ARRAY';
			$row{'typed'} = 1 if $control->{'typed'};
			$row{'hint'} = $control->{'hint'} if defined $control->{'hint'};
			push @controls, \%row;
		}
		$out{$name} = { label => ($def->{'label'} || $name), controls => \@controls };
	}
	return { effects => \%out, palette => \@names };
}

# The current rack, cleaned to the shape the browser keeps. An effect the
# contract no longer names is left out rather than handed to the engine.
sub music_audio_fx_read {
	my $raw = &subs::setting_grabber({ app => 'music', setting => 'audio_fx' });
	my $list = eval { decode_json($raw || '') } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my $effects = ($gb::studio && ref $gb::studio->{'effects'} eq 'HASH') ? $gb::studio->{'effects'} : {};
	my @rack;
	foreach my $insert ( @{$list} ) {
		next unless ref $insert eq 'HASH' && defined $insert->{'name'} && length $insert->{'name'};
		next unless $effects->{ $insert->{'name'} };
		my %values;
		my $stored = (ref $insert->{'values'} eq 'HASH') ? $insert->{'values'} : {};
		foreach my $control ( keys %{$stored} ) {
			my $value = $stored->{$control};
			next unless defined $value && $value =~ /^-?\d+(?:\.\d+)?$/;
			$values{$control} = 0 + $value;
		}
		push @rack, {
			name => $insert->{'name'},
			bypass => ($insert->{'bypass'} ? 1 : 0),
			values => \%values
		};
	}
	my $catalogue = &music_audio_fx_catalogue();
	return {
		ok => 1,
		rack => \@rack,
		effects => $catalogue->{'effects'},
		palette => $catalogue->{'palette'}
	};
}

# Resolve the card an operation names: a 1-based index as a person counts the
# rack, or the effect's wire name or label. The first match wins.
sub music_audio_fx_index($rack, $effect, $index) {
	if (defined $index && length $index) {
		return undef unless $index =~ /^\d+$/;
		my $at = int($index) - 1;
		return undef if $at < 0 || $at > $#{$rack};
		return $at;
	}
	my $want = lc(defined $effect ? $effect : '');
	$want =~ s/^\s+|\s+$//g;
	return undef unless length $want;
	my $catalogue = &music_audio_fx_catalogue();
	foreach my $i ( 0 .. $#{$rack} ) {
		my $name = $rack->[$i]->{'name'};
		my $label = $catalogue->{'effects'}{$name}{'label'} // $name;
		return $i if lc($name) eq $want || lc($label) eq $want;
	}
	return undef;
}

# Write the rack and ask the open Music window to apply it now. The setting is
# the source of truth; the console instruction is the same one a remote setting
# uses (musicSettingApply), so the browser repaints the cards and re-sends the
# engine's own rack without a second channel.
sub music_audio_fx_save($rack) {
	my $json = encode_json($rack);
	&subs::setting_setter({ app => 'music', setting => 'audio_fx', value => $json });
	&Websocket::send('server', { console => &Websocket::console_command('musicSettingApply', 'audio_fx', $json) });
	return $json;
}

# One rack operation: add, set a control, bypass/un-bypass, or remove. Every
# value stays in the contract's 0..100 / dropdown-index space and is bounded
# here, so a controller or a Guide cannot hand the engine a wild number.
sub music_audio_fx_apply {
	my ($op) = @_;
	$op = {} unless ref $op eq 'HASH';
	my $mode = lc(defined $op->{'mode'} ? $op->{'mode'} : (defined $op->{'do'} ? $op->{'do'} : ''));
	$mode =~ s/^\s+|\s+$//g;
	$mode = 'bypass' if $mode eq 'toggle';
	my $read = &music_audio_fx_read();
	my $rack = $read->{'rack'};
	my $effects = $read->{'effects'} || {};
	my %known = map { $_ => 1 } @{ $read->{'palette'} || [] };
	my %by_label = map { lc($effects->{$_}{'label'} || $_) => $_ } keys %{$effects};
	my $named = sub {
		my ($value) = @_;
		return '' unless defined $value;
		my $name = lc($value);
		$name =~ s/^\s+|\s+$//g;
		$name = $by_label{$name} if length($name) && !$known{$name} && $by_label{$name};
		return $name;
	};
	my $result = { ok => 1, mode => $mode };
	if ($mode eq 'add') {
		my $name = $named->(defined $op->{'name'} ? $op->{'name'} : $op->{'effect'});
		return { ok => 0, error => 'Choose one of the audio effects.' } unless length($name) && $known{$name};
		return { ok => 0, error => 'The rack already holds sixteen effects.' } if scalar(@{$rack}) >= 16;
		push @{$rack}, { name => $name, bypass => 0, values => {} };
		$result->{'name'} = $name;
		$result->{'index'} = scalar(@{$rack});
	}
	elsif ($mode eq 'set') {
		my $at = &music_audio_fx_index($rack, (defined $op->{'name'} ? $op->{'name'} : $op->{'effect'}), $op->{'index'});
		return { ok => 0, error => 'Choose which effect to change.' } unless defined $at;
		my $want = lc(defined $op->{'control'} ? $op->{'control'} : '');
		$want =~ s/^\s+|\s+$//g;
		return { ok => 0, error => 'Name the control to set.' } unless length $want;
		my $def = $effects->{ $rack->[$at]->{'name'} } || {};
		my ($control) = grep {
			lc($_->{'control'} // '') eq $want || lc($_->{'label'} // '') eq $want
		} @{ $def->{'controls'} || [] };
		return { ok => 0, error => 'That effect has no such control.' } unless $control;
		my $value = $op->{'value'};
		return { ok => 0, error => 'Give that control a number from 0 to 100.' }
			unless defined $value && $value =~ /^-?\d+(?:\.\d+)?$/;
		$value += 0;
		if (ref $control->{'options'} eq 'ARRAY' && @{ $control->{'options'} }) {
			# A dropdown stores the option's index, not the label.
			my $max = $#{ $control->{'options'} };
			$value = int($value + 0.5);
			$value = 0 if $value < 0;
			$value = $max if $value > $max;
		}
		else {
			$value = 0 if $value < 0;
			$value = 100 if $value > 100;
		}
		$rack->[$at]->{'values'} = {} unless ref $rack->[$at]->{'values'} eq 'HASH';
		$rack->[$at]->{'values'}{ $control->{'control'} } = $value;
		$result->{'name'} = $rack->[$at]->{'name'};
		$result->{'index'} = $at + 1;
		$result->{'control'} = $control->{'control'};
		$result->{'value'} = $value;
	}
	elsif ($mode eq 'bypass') {
		my $at = &music_audio_fx_index($rack, (defined $op->{'name'} ? $op->{'name'} : $op->{'effect'}), $op->{'index'});
		return { ok => 0, error => 'Choose which effect to bypass.' } unless defined $at;
		my $bypass = $op->{'bypass'};
		if (defined $bypass && length $bypass) {
			$bypass = ($bypass =~ /^(?:1|on|yes|true)$/i) ? 1 : 0;
		}
		else {
			$bypass = $rack->[$at]->{'bypass'} ? 0 : 1;
		}
		$rack->[$at]->{'bypass'} = $bypass;
		$result->{'name'} = $rack->[$at]->{'name'};
		$result->{'index'} = $at + 1;
		$result->{'bypass'} = $bypass;
	}
	elsif ($mode eq 'remove') {
		my $at = &music_audio_fx_index($rack, (defined $op->{'name'} ? $op->{'name'} : $op->{'effect'}), $op->{'index'});
		return { ok => 0, error => 'Choose which effect to remove.' } unless defined $at;
		$result->{'name'} = $rack->[$at]->{'name'};
		$result->{'index'} = $at + 1;
		splice @{$rack}, $at, 1;
	}
	else {
		return { ok => 0, error => 'Choose add, set, bypass or remove.' };
	}
	$result->{'audio_fx'} = &music_audio_fx_save($rack);
	$result->{'rack'} = $rack;
	$result->{'effects'} = $effects;
	$result->{'palette'} = $read->{'palette'};
	return $result;
}

# A write handed to a peer. remote_relay_request signs the request with this
# machine's key and returns the peer's body; a dead route is an answer of its
# own, never this machine's result.
sub music_remote_relay($c, $extra = {}) {
	my $result = &Manager::remote_relay_request($c, $extra);
	my $reply = eval { decode_json($result || '') };
	return ref $reply eq 'HASH' ? $reply : { ok => 0, error => 'that machine did not answer' };
}

# Relay one request to a peer's Music route over the signed rail. The caller
# names the path and the form; an unknown or offline peer is refused here.
sub music_remote_send($c, $uuid, $path, $params = {}) {
	return { ok => 0, error => 'that machine is not reachable' }
		unless &music_remote_row($uuid);
	my %form = ref $params eq 'HASH' ? %{$params} : ();
	my $mine = eval { &subs::signatorial_designer() } || '';
	$form{'remoted'} = 'yes';
	$form{'source_signatorial'} = $mine
		if length $mine && !defined $form{'source_signatorial'};
	return &music_remote_relay($c, {
		override => 'manual',
		url => $path,
		type => 'post',
		remote_uuid => $uuid,
		params => \%form,
	});
}

# A read over the same signed rail. The peer's state routes are GETs, and their
# answer is the only proof a command sent a moment ago actually reached that
# machine's player. It never carries `remoted`: a read has no write to hand on.
sub music_remote_get($c, $uuid, $path, $params = {}) {
	return { ok => 0, error => 'that machine is not reachable' }
		unless &music_remote_row($uuid);
	my %form = ref $params eq 'HASH' ? %{$params} : ();
	my $mine = eval { &subs::signatorial_designer() } || '';
	$form{'source_signatorial'} = $mine
		if length $mine && !defined $form{'source_signatorial'};
	return &music_remote_relay($c, {
		override => 'manual',
		url => $path,
		type => 'get',
		remote_uuid => $uuid,
		params => \%form,
	});
}

Manager::app->routes->get('/music/remote_machines' => sub ($c) {
	$c->render(json => &music_remote_picker());
});

# Remember which machine a picker is controlling. scope=widget is the Sound
# taskbar's memory; everything else is the Music window's own.
Manager::app->routes->post('/music/remote_target' => sub ($c) {
	my $scope = (($c->param('scope') // '') eq 'widget') ? 'widget' : 'window';
	my $target = $c->param('target') || '';
	$target = '' if $target eq 'local';
	if ($target && !&music_remote_row($target)) {
		$c->render(json => { ok => 0, error => 'that machine is not reachable' });
		return;
	}
	my $setting = $scope eq 'widget' ? 'widget_target' : 'remote_target';
	&subs::setting_setter({ app => 'music', setting => $setting, value => $target });
	$c->render(json => { ok => 1, scope => $scope, target => $target });
});

# Play, pause, next, previous, open or hand a queue to a machine's Music app.
# A target that is this machine (or a relayed command) acts here; any other
# target is relayed to the machine named.
Manager::app->routes->post('/music/transport' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	my $action = $c->param('action') || '';
	my $files = [];
	if (($c->param('files') // '') ne '') {
		$files = eval { decode_json($c->param('files')) } || [];
	}
	my %opts = (
		files => $files,
		same_order => ($c->param('same_order') ? 1 : 0),
		key => ($c->param('key') || ''),
		remote_uuid => ($c->param('remote_uuid') || ''),
		percent => $c->param('percent'),
		time => $c->param('time'),
		value => $c->param('value'),
		file => $c->param('file')
	);
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	my $ok = &music_transport_local($action, \%opts);
	$c->render(json => { ok => $ok ? 1 : 0, action => $action });
});

# Search this machine's own library/archive and start the match. The local
# Guide's named play and a relayed named play share the same browser console
# commands, so the answer names what this machine is actually playing.
sub music_play_search_local($c, $query, $shuffle, $add) {
	$query = '' unless defined $query && !ref $query;
	$query =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'no search given' } unless length $query;
	my $r = &help_music_file($c, $query, $shuffle, $add);
	return { ok => 0, error => 'found nothing to play', query => $query }
		unless $r && $r->{'found'};
	my @files = (ref $r->{'files'} eq 'ARRAY') ? @{ $r->{'files'} } : ();
	my $list = @files ? \@files : [ $r->{'file'} ];
	my $start = $r->{'start'} || $r->{'file'};
	if (($r->{'kind'} // '') eq 'track') {
		&Websocket::send('server', {
			console => &Websocket::console_command(
				'musicPlayTrack', $start, $list, ($r->{'same_order'} ? 1 : 0), ''),
		});
	}
	else {
		&Websocket::send('server', {
			console => &Websocket::console_command(
				'musicToggle', $list, ($r->{'same_order'} ? 1 : 0)),
		});
	}
	# The console command is not proof the player started: a closed browser or a
	# track still loading answers this route and leaves the player paused. Read
	# the player back for about a second, so the caller can say what really
	# happened instead of trusting the command it just handed over. An add has
	# nothing to start, so it is not read back.
	my $playing;
	my $playing_title = '';
	unless ($r->{'add'}) {
		foreach my $try (1 .. 4) {
			my $state = eval { &music_transport_state() } || {};
			if ($state->{'playing'}) {
				$playing = 1;
				$playing_title = $state->{'title'} // '';
				$playing_title = $state->{'file'} // '' unless length $playing_title;
				last;
			}
			select(undef, undef, undef, 0.25) if $try < 4;
		}
		$playing = 0 unless defined $playing;
	}
	return {
		ok => 1,
		query => $query,
		kind => ($r->{'kind'} // ''),
		title => ($r->{'title'} // ''),
		found => (0 + ($r->{'found'} // 0)),
		count => scalar @{$list},
		add => ($r->{'add'} ? 1 : 0),
		same_order => ($r->{'same_order'} ? 1 : 0),
		(defined $playing ? (playing => $playing) : ()),
		(length $playing_title ? (playing_title => $playing_title) : ()),
	};
}

# The peer half of a targeted named play. The signed relay carries the same
# query the local Guide would run; this machine searches its own library and
# starts the match, so the caller needs no model turn on the peer.
Manager::app->routes->post('/music/play_search' => sub ($c) {
	$c->render(json => &music_play_search_local(
		$c,
		$c->param('query'),
		$c->param('shuffle'),
		$c->param('add'),
	));
});

# The host's own queue, compactly, for a controller that wants a short list to
# pick from. The queue cache is the order its window is showing; the player
# cache names the row that is playing. A long queue is answered around the
# current track, capped so one poll stays small.
sub music_remote_queue {
	my $queue = &subs::cache_get({ app => 'music', context => 'queue' }) || {};
	my $player = &subs::cache_get({ app => 'music', context => 'player' }) || {};
	my $files = (ref $queue->{'files'} eq 'ARRAY') ? $queue->{'files'} : [];
	my $current = $player->{'file'} || '';
	my $total = scalar @{$files};
	my $limit = 300;
	my $index = -1;
	if (length $current) {
		for my $i ( 0 .. $#{$files} ) {
			if (($files->[$i] // '') eq $current) { $index = $i; last; }
		}
	}
	my $start = 0;
	$start = $index - int($limit / 2) if $index >= 0;
	$start = 0 if $start < 0;
	$start = $total - $limit if $start + $limit > $total;
	$start = 0 if $start < 0;
	my $end = $start + $limit - 1;
	$end = $total - 1 if $end > $total - 1;
	my @songs;
	foreach my $file ( @{$files}[$start .. $end] ) {
		next unless defined $file && length $file;
		my @parts = split m{/}, $file;
		my $title = basename($file);
		$title =~ s/\.[^.\/]+$//;
		push @songs, {
			file => $file,
			title => (&subs::format_name($title) || $title),
			album => (@parts >= 2 && $parts[-2] ne '') ? &subs::format_name($parts[-2]) : '',
			artist => (@parts >= 3 && $parts[-3] ne '') ? &subs::format_name($parts[-3]) : '',
			current => (length $current && $file eq $current) ? 1 : 0
		};
	}
	return { ok => 1, total => $total, start => $start, count => scalar @songs, file => $current, songs => \@songs };
}

# ---- the controlled machine's outputs --------------------------------------
#
# The table has an internal speaker, the server player, and every peer as an
# output. A controller asks which one that machine is playing through and picks
# one; the choice is the host's own setting, written on the host, and only the
# host's browser is asked to notice it.
sub music_output_on($state) {
	return ($state // '') =~ /^(?:on|stereo|left|right)$/ ? 1 : 0;
}

sub music_output_catalogue($source_signatorial = '') {
	my $settings = &subs::settings_grabber({ app => 'music' }) || {};
	my $mao = eval { decode_json($settings->{'mao'} // '') } || {};
	my $self = &subs::signatorial_designer();
	my $rows = &subs::remote_machine_lister() || [];
	# The controller asking for this list is a peer of the machine it is
	# controlling. Name it as This machine so the person can send the room's
	# sound back to the laptop they are holding, not guess at its hostname.
	# A lister that has dropped the source row keeps it here; the choice is
	# still the host's own, and an unreachable key simply never plays.
	my @rows = @{$rows};
	if (length $source_signatorial && !grep { ($_->{'signatorial'} || '') eq $source_signatorial } @rows) {
		my $source_row = &subs::db_query('select * from remote_machines where signatorial=?', $source_signatorial)->hashes->[0];
		push @rows, $source_row if $source_row;
	}
	# The server row owns the `srv` player's hardware; the controller resolves
	# a key to the machine it names so the Device picker can follow the Output.
	my ($server) = grep { ($_->{'device'} || '') eq 'server' && ($_->{'connection'} || '') eq 'active' } @rows;
	my (@outputs, %seen);
	my $add = sub {
		my ($key, $label, $uuid) = @_;
		return unless defined $key && length $key && !$seen{$key}++;
		my $state = $mao->{$key} // 'off';
		$state = 'off' unless $state =~ /^(?:off|on|stereo|left|right)$/;
		push @outputs, {
			key => $key,
			label => $label,
			uuid => ($uuid || ''),
			state => $state,
			on => &music_output_on($state)
		};
	};
	$add->('me', (&subs::machine_name() || &subs::ui('This machine')) . ' (' . &subs::ui('internal speaker') . ')');
	$add->('srv', &subs::ui('Server'), ($server ? $server->{'uuid'} : ''));
	foreach my $rm ( @rows ) {
		next if (($rm->{'hostname'} || '') eq 'me' && ($rm->{'ip'} || '') eq '127.0.0.1');
		next if $self && (($rm->{'signatorial'} || '') eq $self);
		my $key = $rm->{'fqdn'} || $rm->{'ip'} || '';
		next unless length $key;
		# Loopback is this machine under another name, never a speaker: a
		# peer row left with 127.0.0.1 is a stale address, not an output.
		next if $key =~ /^(?:127\.|localhost$|\[?::1\]?$)/i;
		my $label = &subs::device_hostname_better($rm->{'hostname'}, '', $rm->{'fqdn'}) || $rm->{'hostname'} || $key;
		if (length $source_signatorial && (($rm->{'signatorial'} || '') eq $source_signatorial)) {
			$label = &subs::ui('This machine') . ' (' . $label . ')';
		}
		$add->($key, $label, $rm->{'uuid'});
	}
	my $current = 'me';
	foreach my $output ( @outputs ) {
		if ($output->{'on'}) { $current = $output->{'key'}; last; }
	}
	return { ok => 1, outputs => \@outputs, current => $current };
}

# Choosing an output is a choice, not an addition: the picked one is the output
# the machine plays through, so every other key is written off. Keys the machine
# has written before stay in the map (as off) so the stream still knows them.
sub music_output_pick($key) {
	my $catalogue = &music_output_catalogue();
	return 0 unless grep { $_->{'key'} eq $key } @{$catalogue->{'outputs'}};
	my $settings = &subs::settings_grabber({ app => 'music' }) || {};
	my $mao = eval { decode_json($settings->{'mao'} // '') } || {};
	foreach my $other ( keys %{$mao} ) { $mao->{$other} = 'off'; }
	$mao->{$key} = 'on';
	&subs::setting_setter({ app => 'music', setting => 'mao', value => encode_json($mao) });
	# The setting is data; the host's player is what has to move its stream now.
	&Websocket::send('server', { console => &Websocket::console_command('musicOutputApply', encode_json($mao)) });
	return 1;
}

# ---- the controlled machine's physical devices -----------------------------
#
# A stream output says where the player's copy goes; a device says which
# speaker, headphone jack or Bluetooth sink that machine's own sound comes out
# of. It is the same default the Sound app's IO section sets, read and written
# on the controlled machine so the controller never changes its own hardware.
sub music_remote_devices_read {
	my $status = eval { &subs::sound_status() } || {};
	my @outputs;
	foreach my $device ( @{ $status->{'outputs'} || [] } ) {
		next unless ref $device eq 'HASH' && defined $device->{'id'} && length $device->{'id'};
		push @outputs, {
			id => $device->{'id'},
			label => ($device->{'name'} || $device->{'id'}),
			default => ($device->{'default'} ? 1 : 0)
		};
	}
	my $current = (ref $status->{'output'} eq 'HASH') ? ($status->{'output'}->{'id'} // '') : '';
	return {
		ok => 1,
		backend => ($status->{'backend'} || ''),
		outputs => \@outputs,
		current => $current
	};
}

sub music_remote_device_pick($id) {
	return 0 unless defined $id && length $id;
	my $result = eval { &subs::sound_default('output', $id) } || {};
	return (ref $result eq 'HASH' && $result->{'ok'}) ? 1 : 0;
}

# The controlled machine's own outputs, for the Sound window's Remote pill. A
# machine that has gone offline answers as the transport does.
Manager::app->routes->get('/music/remote_outputs' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	$c->render(json => &music_output_catalogue($c->param('source_signatorial') || ''));
});

# The controlled machine's physical outputs, for the Sound window's Remote
# pill. A machine with no sound backend answers an empty list, not an error.
Manager::app->routes->get('/music/remote_devices' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	$c->render(json => &music_remote_devices_read());
});

# Pick the speaker, headphones or Bluetooth sink the controlled machine plays
# through. The write is its default output, exactly as the Sound app sets it.
Manager::app->routes->post('/music/remote_device' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	my $id = $c->param('id') || '';
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	my $ok = &music_remote_device_pick($id);
	$c->render(json => { ok => $ok ? 1 : 0, id => $id });
});

# Pick the output the controlled machine plays through. It is the host's own
# `mao` setting, so a controller never changes this machine's outputs.
Manager::app->routes->post('/music/remote_output' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	my $output = $c->param('output') || '';
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	my $ok = &music_output_pick($output);
	$c->render(json => { ok => $ok ? 1 : 0, output => $output });
});

# A short list of the controlled machine's own queue, for the Sound window's
# Remote pill. A machine that has gone offline answers as the transport does.
Manager::app->routes->get('/music/remote_queue' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	$c->render(json => &music_remote_queue());
});

# What the target's player is doing. The taskbar widget and the Music window
# both read this shape, so a remote room looks the same in either place.
Manager::app->routes->get('/music/transport_state' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	$c->render(json => &music_transport_state());
});

# One playback setting, written where the controlled machine's player reads it.
Manager::app->routes->post('/music/remote_setting' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	my $setting = $c->param('setting') || '';
	my $value = $c->param('value');
	unless ($music_remote_setting{$setting}) {
		$c->render(json => { ok => 0, error => 'that setting cannot be controlled remotely' });
		return;
	}
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	my $ok = &music_remote_setting_write($setting, $value);
	$c->render(json => { ok => $ok ? 1 : 0, setting => $setting });
});

# The controlled machine's audio-effects rack: the catalogue and the effects
# already in it. A controller reads this before adding or changing one.
Manager::app->routes->get('/music/remote_effects' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	$c->render(json => &music_audio_fx_read());
});

# Add an effect, set one of its controls, bypass/un-bypass it, or remove it.
# The write is the host's own `audio_fx` setting, so a controller never changes
# this machine's rack.
Manager::app->routes->post('/music/remote_effect' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	my $result = &music_audio_fx_apply({
		mode => $c->param('mode') // $c->param('do'),
		name => $c->param('name') // $c->param('effect'),
		index => $c->param('index'),
		control => $c->param('control'),
		value => $c->param('value'),
		bypass => $c->param('bypass')
	});
	$c->render(json => $result);
});

# The controlled machine's playback settings, for the panel to show the values
# its player is actually using instead of this machine's.
Manager::app->routes->get('/music/remote_settings' => sub ($c) {
	my $target = $c->param('target') || '';
	my $remoted = (($c->param('remoted') // '') eq 'yes') ? 1 : 0;
	if ($target && $target ne 'local' && !$remoted) {
		my $rm = &music_remote_row($target);
		unless ($rm) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' });
			return;
		}
		$c->param('remote_uuid' => $rm->{'uuid'});
		$c->param('subprocess' => 'yes');
		$c->render(json => &music_remote_relay($c));
		return;
	}
	my $settings = &subs::settings_grabber({ app => 'music' }) || {};
	$c->render(json => {
		ok => 1,
		normalize => ($settings->{'normalize'} || 'off'),
		video => (eval { decode_json($settings->{'video'} // '') } || {}),
		equalizer => (eval { decode_json($settings->{'equalizer'} // '') } || {})
	});
});

1;
