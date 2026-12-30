package Manager;

# manager_sound: the Sound app and the taskbar's volume reading.
#
# The status route is deliberately outside the /manager/sound prefix: it is
# read-only, and the taskbar widget must work for a resident session too. The
# window and the writes live under /manager/sound, which the tier table keeps
# at resident - the same desk as the rest of /manager.
#
# The four sound levels live here too: the house level is a setting, and one
# app's profile is the same setting on that app's row, so the widget and the
# window save through these routes and read the same resolved answer.
#
# The house patchbay's plan is one setting too (Domain::Audio); the window reads
# it with the page and saves it through /manager/sound/plan, while the taskbar's
# status poll stays free of the engine's socket.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json);
use JawnOS::Domain::Voice ();

# The device reading plus the levels the house resolves from it. One shape, so
# the widget's poll and the window's render never disagree. `level` is the house
# setting itself; `house_level` is where the house actually is, and `override`
# names the running app whose profile is holding it there when the two differ, so
# the level control can show the real mode instead of the setting it would write.
sub sound_reading {
	my $status = eval { &subs::sound_status() } || { ok => 0, outputs => [], inputs => [] };
	$status->{'level'} = eval { &subs::sound_house_setting_level() } || 'sound';
	$status->{'house_level'} = eval { &subs::sound_house_level() } || $status->{'level'};
	$status->{'profiles'} = eval { &subs::sound_profiles_list() } || [];
	my $running = eval { &subs::sound_running_levels() } || { levels => {}, order => [] };
	my $override;
	foreach my $app ( @{ $running->{'order'} || [] } ) {
		my $level = $running->{'levels'}->{$app} // 'passive';
		next if $level eq 'passive';
		$override = { app => $app, level => $level };
		last;
	}
	$status->{'override'} = $override;
	# The wake listener's settings and its one state file. It rides the same
	# reading so the taskbar's two-a-minute poll and the window never disagree.
	$status->{'wake'} = eval {
		JawnOS::Domain::Voice::voice_status({ inputs => $status->{'inputs'} })
	} || { ok => 0, error => 'the wake listener reading failed' };
	return $status;
}

# GET /manager/sound
sub action_53020 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $reading = &sound_reading();
	# The datalist is only for the window; the widget's poll stays small.
	$reading->{'apps'} = eval { &subs::sound_app_choices() } || [];
	my $contents = $c->render_to_string(
		template => 'apps/sound',
		status => $reading,
	);
	my $window = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'sound',
		contents => $contents,
	}, $timestamp);
	$c->render(json => { window => $window });
}

# GET /manager/sound_status
sub action_53021 {
	my $c = shift;
	# The taskbar's Sound widget, its panel and the Sound app all read the same
	# shape, and building it asks the audio stack several times (devices, house
	# level, profiles, running levels, the wake listener). One reading is taken
	# and shared for a couple of seconds (see subs::poll_snapshot); a POST under
	# /manager/sound drops it, so a volume change shows at once.
	$c->render(json => &subs::poll_snapshot({
		name  => 'sound_status',
		ttl   => 2,
		build => \&sound_reading,
	}));
}

# POST /manager/sound/volume
sub action_53022 {
	my $c = shift;
	my $result = eval {
		&subs::sound_set(
			$c->param('kind'),
			$c->param('id'),
			$c->param('volume'),
		);
	};
	$c->render(json => $result || { ok => 0, error => 'the volume could not be set' });
}

# POST /manager/sound/mute
sub action_53023 {
	my $c = shift;
	my $result = eval {
		&subs::sound_mute(
			$c->param('kind'),
			$c->param('id'),
			$c->param('mute'),
		);
	};
	$c->render(json => $result || { ok => 0, error => 'the mute state could not be set' });
}

# POST /manager/sound/default
sub action_53024 {
	my $c = shift;
	my $result = eval {
		&subs::sound_default(
			$c->param('kind'),
			$c->param('id'),
		);
	};
	$c->render(json => $result || { ok => 0, error => 'the default device could not be set' });
}

# POST /manager/sound/level - the house level from the widget or the window
sub action_53025 {
	my $c = shift;
	eval { &subs::sound_house_level_write($c->param('level')) };
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::remote_relay_request($c, { dissemination => 'yes' }); };
	}, { name => 'sound level relay' });
	$c->render(json => &sound_reading());
}

# POST /manager/sound/profile - one app's own level
sub action_53026 {
	my $c = shift;
	eval { &subs::sound_app_level_write($c->param('app'), $c->param('level')) };
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::remote_relay_request($c, { dissemination => 'yes' }); };
	}, { name => 'sound profile relay' });
	$c->render(json => &sound_reading());
}

# POST /manager/sound/plan - save the house's routing plan and its uplink.
# The uplink is a house setting too, so it rides this existing save path rather
# than a route of its own: a request may carry a plan, an uplink, or both. A
# request with only an uplink must not overwrite the stored plan with an empty
# document, so each half is saved only when it was posted.
sub action_53030 {
	my $c = shift;
	my $raw = $c->param('plan');
	my $uplink = $c->param('uplink');

	my $saved_plan;
	my $saved_uplink;
	if (defined $raw && length $raw) {
		my $plan = eval { decode_json($raw) };
		$saved_plan = eval { &subs::audio_plan_write($plan) };
		$saved_plan = { ok => 0, error => 'the plan could not be saved' }
			unless ref $saved_plan eq 'HASH';
	}
	# Delegated routes are sent to their peers' engines over the house's
	# authenticated session (P5, job 00000800) as soon as the plan is saved: one
	# `delegate` frame per delegated sink, and a peer that is unreachable is
	# reported under `delegation.results` rather than failing the save.
	if ($saved_plan && $saved_plan->{ok}) {
		my $delegated = eval { &subs::audio_delegation_send() };
		$saved_plan->{delegation} = $delegated if ref $delegated eq 'HASH';
	}
	if (defined $uplink) {
		$saved_uplink = eval { &subs::audio_uplink_write($uplink) };
		$saved_uplink = { ok => 0, error => 'the uplink could not be saved' }
			unless ref $saved_uplink eq 'HASH';
	}

	my $result;
	if ($saved_plan && $saved_uplink) {
		$result = { %{$saved_plan}, %{$saved_uplink} };
		$result->{ok} = ($saved_plan->{ok} && $saved_uplink->{ok}) ? 1 : 0;
		$result->{error} = $saved_plan->{error} || $saved_uplink->{error}
			unless $result->{ok};
	}
	elsif ($saved_plan)    { $result = $saved_plan }
	elsif ($saved_uplink)  { $result = $saved_uplink }
	else {
		$result = { ok => 0, error => 'the plan could not be saved' };
	}
	$c->render(json => $result);
}

# GET /manager/sound/plan - the saved plan, the switch and the engine's answer
sub action_53031 {
	my $c = shift;
	$c->render(json => eval { &subs::audio_plan_status() }
		|| { plan => { sources => [], buses => [], sinks => [], routes => [] }, manage => 0, engine_available => 0 });
}

# POST /manager/sound/manage - the master switch beside the management line
sub action_53032 {
	my $c = shift;
	my $on = ($c->param('manage') || '') =~ /^(?:1|yes|on|true)$/i ? 1 : 0;
	my $result = eval { &subs::audio_manage_set($on) };
	$c->render(json => $result || { ok => 0, error => 'the switch could not be saved' });
}

# POST /manager/sound/param - one live fader on the running patch. The route
# number is the 0-based index in the plan's routes array; the engine clamps the
# value and refuses a muted route, so its answer is what the page shows.
#
# `target=patch_source` addresses a source instead: `source` is the 0-based
# index in the plan's `sources` array, and `name` is `gain`, `mute` or one
# `<insert>.<control>` the source actually armed. The engine is the authority on
# whether that insert is in the source's chain, exactly as it is for a route.
sub action_53033 {
	my $c = shift;
	my $target = $c->param('target');
	my $name   = $c->param('name');
	my $value  = $c->param('value');

	if (defined $target && $target eq 'patch_source') {
		my $source = $c->param('source');
		my $error;
		if (!defined $source || $source !~ /\A\d+\z/) {
			$error = 'a source number is a whole, non-negative index';
		}
		elsif (!defined $name || ($name ne 'gain'
			&& $name ne 'mute'
			&& $name !~ /\A[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*\z/)) {
			$error = 'a source fader is named gain, mute or <insert>.<control>';
		}
		elsif (!defined $value
			|| $value !~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/) {
			$error = 'a fader value is a finite number';
		}
		if ($error) {
			$c->render(json => { ok => 0, error => $error });
			return;
		}
		require JawnOS::Audio::Engine;
		my $result = eval {
			JawnOS::Audio::Engine::audio_engine_patch_source_param(
				$source + 0, $name, $value + 0,
			);
		};
		$c->render(json => $result || { ok => 0, error => 'the source fader could not be set' });
		return;
	}

	my $route = $c->param('route');

	my $error;
	if (!defined $route || $route !~ /\A\d+\z/) {
		$error = 'a route number is a whole, non-negative index';
	}
	elsif (!defined $name || ($name ne 'gain' && $name ne 'pan')) {
		$error = 'a patch fader is named gain or pan';
	}
	elsif (!defined $value
		|| $value !~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/) {
		$error = 'a fader value is a finite number';
	}

	if ($error) {
		$c->render(json => { ok => 0, error => $error });
		return;
	}

	require JawnOS::Audio::Engine;
	my $result = eval {
		JawnOS::Audio::Engine::audio_engine_patch_param($route + 0, $name, $value + 0);
	};
	$c->render(json => $result || { ok => 0, error => 'the fader could not be set' });
}

# POST /manager/sound/device - the interface the engine opens, and optionally
# the PipeWire card profile it plays through. The picker writes the
# supervisor's startup copy and, while the engine is up, quits it so the
# supervisor restarts on the new device.
sub action_53034 {
	my $c = shift;
	my $result = eval {
		&subs::audio_engine_device_write(
			$c->param('backend'), $c->param('device'),
			$c->param('profile'), $c->param('card'),
		);
	};
	$c->render(json => $result || { ok => 0, error => 'the engine device could not be saved' });
}

# GET /manager/sound/apps - the Apps pill: the house channels, the JawnOS app
# levels and every playback and recording stream the sound system reports.
sub action_53035 {
	my $c = shift;
	my $reading = eval { &subs::sound_apps_reading() };
	$c->render(json => $reading || {
		ok => 0, error => 'the streams could not be read',
		channels => {}, apps => [], playback => [], recording => [],
	});
}

# POST /manager/sound/app - one fader, mute or app level from the Apps pill.
# kind is channel, app, playback or recording; a successful answer carries the
# fresh reading so the window updates from one response.
sub action_53036 {
	my $c = shift;
	my $result = eval {
		&subs::sound_apps_set(
			$c->param('kind'),
			$c->param('name'),
			$c->param('id'),
			$c->param('volume'),
			$c->param('muted'),
			$c->param('level'),
		);
	};
	$result = { ok => 0, error => 'the sound could not be set' } unless ref $result eq 'HASH';
	if ($result->{'ok'}) {
		my $reading = eval { &subs::sound_apps_reading() } || {};
		$result = { %{$reading}, %{$result} };
	}
	$c->render(json => $result);
}

# POST /manager/sound/monitor - monitor several inputs at once, or stop or
# read the monitor. `channels` is a comma list (`0,1`) or a JSON array; one
# channel is the historical Listen and keeps its behaviour. The engine builds
# one strip per input and sums them on the output, so `gain`, `pan` and the
# insert chain are the same controls a single Listen has.
#
# The patchbay is the house's multi-source path when a plan is running: every
# routed source already mixes to the sink, and `sources[]` in its status names
# them. This route is for hearing several device inputs before a plan exists.
sub action_53037 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $action = $c->param('action');
	$action = 'start' unless defined $action && length $action;
	if ($action eq 'status') {
		# The Listen panel is on screen and someone is watching the inputs:
		# this read renews the capture lease rather than probing it.
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_status({ probe => 0 }));
		return;
	}
	if ($action eq 'stop') {
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_stop());
		return;
	}
	if ($action ne 'start') {
		$c->render(json => { ok => 0, error => 'choose an action: start, stop or status' }, status => 400);
		return;
	}

	my ($error, $channels) = &sound_monitor_channels($c->param('channels'));
	if (defined $error) {
		$c->render(json => { ok => 0, error => $error }, status => 400);
		return;
	}

	my $gain = &sound_monitor_number($c->param('gain'), 0.8, 0, 4);
	if (!defined $gain) {
		$c->render(json => { ok => 0, error => 'gain must be a finite number between 0 and 4' }, status => 400);
		return;
	}
	my $pan = &sound_monitor_number($c->param('pan'), 0, -1, 1);
	if (!defined $pan) {
		$c->render(json => { ok => 0, error => 'pan must be a finite number between -1 and 1' }, status => 400);
		return;
	}

	my @inserts;
	my $inserts = $c->param('inserts');
	if (defined $inserts && length $inserts) {
		for my $part (split /,/, $inserts) {
			$part =~ s/\A\s+|\s+\z//g;
			next unless length $part;
			if ($part !~ /\A[a-z][a-z0-9_]*\z/) {
				$c->render(json => { ok => 0, error => "no such insert: $part" }, status => 400);
				return;
			}
			push @inserts, $part;
		}
	}

	# Studio's monitor carries its own capture only by default: folding the
	# machine's mix into it makes the page's own monitor audible again.
	my $system = $c->param('system');
	my $system_value = 0;
	if (defined $system && length $system) {
		if ($system !~ /\A\s*(?:0|1|true|false)\s*\z/i) {
			$c->render(json => { ok => 0, error => 'system must be 0 or 1' }, status => 400);
			return;
		}
		$system_value = ($system =~ /\A\s*(?:0|false)\s*\z/i) ? 0 : 1;
	}

	my $answer = eval {
		JawnOS::Audio::Engine::audio_engine_listen_channels(
			$channels, $gain, $pan, \@inserts, $system_value,
		);
	};
	$answer = { ok => 0, error => 'the monitor could not be started' }
		unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# GET /manager/sound/targets - every level the Guide can name: the machine's
# default output, the house channels, the apps, the live streams and the other
# sinks and sources. `device` is local by default.
sub action_53038 {
	my $c = shift;
	my $result = eval { &subs::sound_targets({ device => $c->param('device') }) };
	$result = { ok => 0, supported => 0, error => 'the sound targets could not be read', targets => [], devices => [] }
		unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# GET /manager/sound/wake - the listener's own reading, without the devices.
# The overlay polls this every two seconds for the listening ring, so it must
# not build the whole sound reading (every output, input, level and profile)
# for one small wake state. voice_status with no device list is the same JSON
# without that cost; the Sound window gets its device picker from /manager/sound.
sub action_53050 {
	my $c = shift;
	my $reading = eval { JawnOS::Domain::Voice::voice_status({ inputs => [] }) } || { ok => 0 };
	$c->render(json => $reading);
}

# POST /manager/sound/wake - save the dropdown, start/stop, test the mic
sub action_53051 {
	my $c = shift;
	my $action = $c->param('action') || 'save';
	my %changes;
	$changes{'mode'} = $c->param('mode') if defined $c->param('mode');
	$changes{'input'} = $c->param('input') if defined $c->param('input');
	$changes{'cutoff'} = $c->param('cutoff') if defined $c->param('cutoff');
	$changes{'voice'} = $c->param('voice') if defined $c->param('voice');
	$changes{'duck_percent'} = $c->param('duck_percent') if defined $c->param('duck_percent');
	$changes{'preference'} = $c->param('preference') if defined $c->param('preference');
	foreach my $flag (qw(speak follow_up notify duck chime filter_machine only_me)) {
		$changes{$flag} = $c->param($flag) if defined $c->param($flag);
	}
	my $result = eval { JawnOS::Domain::Voice::voice_control($action, \%changes) }
		|| { ok => 0, error => 'the wake listener could not be changed' };
	$result->{'wake'} = eval { (&sound_reading())->{'wake'} } || { ok => 0 };
	$c->render(json => $result);
}

# POST /manager/sound/wake/ask - the spoken Guide's own brain, with the
# answer returned instead of played on a watch. This is the same voice_brain
# the watch and the Pen page use, so a spoken request can act (play, pause,
# make an appointment) and ask its confirmation, not only answer in prose.
sub action_53053 {
	my $c = shift;
	my $text = $c->param('text') // '';
	$text =~ s/^\s+|\s+$//g;
	my $device = $c->param('device') // '';
	$device =~ s/^\s+|\s+$//g;
	$device = 'desktop-' . (&subs::machine_hostname() || 'local') unless length $device;
	my $group = $c->param('group') // '';
	# A turn that lost the room's claim must not act or speak. The holder is
	# the device the arbiter granted; an empty reading means no lease (an older
	# desktop or an expired room), which keeps the ordinary path open.
	my $holder = eval { &subs::voice_claim_holder($group) } || '';
	if (length $holder && lc($holder) ne lc($device)) {
		$c->render(json => {
			ok => 1, handled => 0, said => '', action => '', kind => 'answer',
			speak => 0, kinds => &subs::guide_speech_kinds(), error => '',
			yielded => 1, holder => "$holder",
		});
		return;
	}
	my $person = eval { $c->session('person_uuid') };
	$person = undef if !defined $person || ref $person || !length $person;
	unless (defined $person) {
		my $paired = eval { $c->session('app_device') || $c->session('device_uuid') };
		if (defined $paired && !ref $paired && length $paired) {
			my $row = eval { &subs::person_for_device($paired) };
			$person = $row->{'uuid'}
				if ref $row eq 'HASH' && defined $row->{'uuid'} && !ref $row->{'uuid'} && length $row->{'uuid'};
		}
	}
	my $character = eval {
		require JawnOS::Domain::Voice unless defined &JawnOS::Domain::Voice::voice_widget_layout_read;
		my $layout = JawnOS::Domain::Voice::voice_widget_layout_read();
		(ref $layout eq 'HASH' ? ($layout->{'character'} // '') : '');
	} || '';
	$character =~ s/^\s+|\s+$//g;
	# The desktop listener's spoken turn shows in Jawn's speech bubble, so it
	# belongs to the one shared ambient thread every panel reads.
	my $conversation = &subs::guide_conversation_key({
		base => 'thejawn_bubble',
		person => $person,
		device => &subs::device_setter(),
		(length $character ? (character => $character) : ()),
	});
	my $reply = '';
	my $meta = {
		edt => 'desktop',
		chip_id => $device,
		conversation => $conversation,
		ts => time(),
		source => 'voice',
		reply_sink => sub { $reply = $_[0] if defined $_[0] },
	};
	my $brain = eval { &subs::voice_brain($text, $meta) };
	my $error = $@ ? "$@" : '';
	my $said = length $reply ? $reply
		: (ref $brain eq 'HASH' ? ($brain->{'said'} // $brain->{'observation'} // '') : '');
	# The reply's kind and the associate's response-type table are returned with
	# the answer: the listener still shows the words on its bubble, but speaks
	# only the kinds ticked in the Guide associate's configuration (answers,
	# questions and errors by default; action confirmations stay silent).
	my $kind = &subs::guide_response_kind($brain);
	$c->render(json => {
		ok => 1,
		handled => (ref $brain eq 'HASH' && $brain->{'handled'}) ? 1 : 0,
		said => "$said",
		action => (ref $brain eq 'HASH' ? ($brain->{'action'} // '') : ''),
		kind => "$kind",
		speak => (&subs::guide_speech_allowed($kind) ? 1 : 0),
		kinds => &subs::guide_speech_kinds(),
		error => "$error",
	});
}

# GET /manager/sound/wake/face - the floating desktop widget's face.
# The same character Health's Guide pill selected is drawn by the same partial
# the manager page companion uses, so the native Jawn and the page never wear
# different faces or clothes.
sub action_53054 {
	my $c = shift;
	my $asked = $c->param('character') // '';
	my $character = length $asked
		? eval { &subs::guide_character_normalize($asked) }
		: eval { &subs::guide_character_normalize(&subs::guide_character_setting('guide_character')) };
	$character ||= 'jawn';
	my $part = eval { &subs::guide_character_partial($character) } || 'persona/face';
	my $data = eval { &subs::guide_character_data($character) };
	my %args = ($part eq 'persona/character' && $data) ? (character => $data) : ();
	$c->res->headers->content_type('image/svg+xml');
	$c->render(text => $c->render_to_string(template => $part, %args));
}

# GET /manager/sound/wake/layout - the open page's in-app windows and the
# companion's ranked spots, for the floating widget's own avoidance.
sub action_53055 {
	my $c = shift;
	my $layout = eval { JawnOS::Domain::Voice::voice_widget_layout_read() } || {};
	# The page's last report time rides beside the layout, outside its
	# content: the widget can tell a live page from a persisted layout
	# without the unchanged heartbeat rewriting the watched file.
	my $beat = eval { JawnOS::Domain::Voice::voice_widget_layout_beat_read() } || 0;
	$layout = { %$layout, '_beat_at' => $beat };
	$c->render(json => $layout);
}

# POST /manager/sound/wake/layout - the page reports that layout when the
# native widget owns the desk.
sub action_53056 {
	my $c = shift;
	my $text = $c->param('layout') // '';
	my $layout = eval { decode_json($text) };
	if (ref $layout ne 'HASH') {
		$c->render(json => { ok => 0, error => 'the layout could not be read' });
		return;
	}
	my $ok = eval { JawnOS::Domain::Voice::voice_widget_layout_save($layout) };
	$c->render(json => { ok => $ok ? 1 : 0 });
}

# POST /manager/sound/wake/spot - the floating widget reports where his face
# stands on the glass, so the page companion can take the same place back when
# adaptive hands the face to it on focus. The newest stamp wins.
sub action_53062 {
	my $c = shift;
	my $result = eval {
		JawnOS::Domain::Voice::voice_companion_spot_save({
			left => $c->param('left'),
			top => $c->param('top'),
			surface => $c->param('surface'),
			at => $c->param('at'),
			manual => $c->param('manual'),
		});
	};
	$result = { ok => 0, error => 'the spot could not be saved' }
		unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/say/mute - stop the reply that is speaking now. The voice card's
# and speech bubble's Mute controls and the native widget call this: it kills
# the current say_it child, asks every page to stop browser speech, and writes
# the token the desktop wake listener watches to stop its own Piper playback.
sub action_53063 {
	my $c = shift;
	my $stopped = eval { &subs::say_mute() } || 0;
	$c->render(json => { ok => 1, stopped => $stopped });
}

# POST /manager/sound/wake/notice - the listener's card over the desk. The
# desktop notification is the listener's own fallback; this frame is what the
# open manager pages show even when the system notification daemon is quiet.
sub action_53052 {
	my $c = shift;
	my $text = $c->param('text') // '';
	my $title = $c->param('title') // 'Jawn';
	my $kind = $c->param('kind') // 'notice';
	my $uuid = 'jawn-voice-' . time() . '-' . int(rand(1_000_000));
	&Websocket::send('server', {
		type => 'voice',
		uuid => "$uuid-voice",
		state => "$kind",
		title => "$title",
		text => "$text",
		timestamp => time(),
	});
	$c->render(json => { ok => 1 });
}

# POST /manager/sound/wake/claim - one listener owns the room's microphone.
# A device asks for the lease when its wake word fires; the arbiter elects one
# and the rest receive decision=yield. Boards may also use /watch/voice/claim;
# the hub accepts this route over the signed peer rail for a machine that has
# no local arbiter. Form fields and a JSON body are both read.
sub action_53064 {
	my $c = shift;
	my $body = eval { $c->req->json };
	my %args = ref $body eq 'HASH' ? %$body : ();
	foreach my $key (qw(action device chip_id kind group place onset_ms onset
		confidence snr preference ui_focused explicit transport lease_ms window_ms forward)) {
		my $value = $c->param($key);
		next unless defined $value;
		$args{$key} = $value;
	}
	my $allowed = 0;
	if (($c->session('authentication') // '') eq 'approved') {
		$allowed = 1;
	}
	else {
		my $sig = $c->param('signatorial') || '';
		my $peer = $sig
			? &subs::db_select('remote_machines', undef, { signatorial => $sig })->hash
			: undef;
		if ($peer && $peer->{'pubkey'} && &subs::peer_verify($c, $peer)) {
			$allowed = 1;
		}
		elsif (eval { &subs::embedded_authorizer($c) }) {
			$allowed = 1;
		}
	}
	unless ($allowed) {
		return $c->render(json => { ok => 0, error => 'not allowed' }, status => 403);
	}
	$args{'device'} = $args{'chip_id'}
		if (!length($args{'device'} // '') && length($args{'chip_id'} // ''));
	my $result = eval { &subs::voice_claim_request(\%args) };
	$result = { ok => 0, error => 'the claim could not run' } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# GET /manager/sound/wake/menu - the one context menu both Jawns show. The
# page companion and the native floating widget render the same rows; each
# maps a row id to its own action. Keeping the spec here is what stops the two
# menus from drifting apart.
sub action_53057 {
	my $c = shift;
	my $menu = eval { JawnOS::Domain::Voice::voice_companion_menu() }
		|| { ok => 0, groups => [] };
	$c->render(json => $menu);
}

# The phone overlay's own companion reading. The in-page companion and the
# Android window draw the same character, mood, status and size; the native
# window asks this route before it resizes or changes coat, and its page asks
# again on a slow beat so a Health change reaches the glass without a reload.
sub companion_overlay_reading {
	my $on = &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion' });
	$on = &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion', device => 'all' })
		unless defined $on && !ref $on && length $on;
	$on = (defined $on && !ref $on && $on eq 'on') ? 1 : 0;

	my $size = &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_size' });
	$size = &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_size', device => 'all' })
		unless defined $size && !ref $size && length $size;
	$size = 'medium' unless defined $size && !ref $size
		&& ($size eq 'small' || $size eq 'medium' || $size eq 'large' || $size eq 'xl'
			|| $size eq 'gigantic' || $size eq 'humungous');

	my $status = &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_status' });
	$status = &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_status', device => 'all' })
		unless defined $status && !ref $status && length $status;
	$status = 'active' unless defined $status && !ref $status
		&& ($status eq 'active' || $status eq 'calm' || $status eq 'idle');

	my $mood = eval { &subs::the_jawn_mood_name(&subs::the_jawn_mood_read()) } || 'calm';
	my $character = eval {
		&subs::guide_character_normalize(&subs::guide_character_setting('guide_character'))
	} || 'jawn';
	my $part = eval { &subs::guide_character_partial($character) } || 'persona/face';
	my $data = eval { &subs::guide_character_data($character) };
	my $frame_inset = eval { &subs::guide_character_frame_inset($character) };
	my $shuffle_minutes = eval { &subs::guide_character_shuffle_minutes() } || 720;
	my $character_transition = eval { &subs::guide_character_transition() } || 'shuffle';
	my $relocate_transition = eval { &subs::guide_character_relocate_transition() } ? 1 : 0;

	# The same six size boxes the page companion draws; the phone's are one
	# step down from the desktop's. `Voice.pm` owns both tables, so the
	# overlay and the page cannot disagree about how big Medium is.
	my $mobile = (&subs::device_setter() eq 'mobile') ? 1 : 0;
	my $sizes = eval { JawnOS::Domain::Voice::voice_companion_sizes($mobile ? 'mobile' : 'desktop') }
		|| { small => [56,67], medium => [72,86], large => [96,115], xl => [128,154], gigantic => [192,230], humungous => [256,307] };
	my $dim = $sizes->{$size} || $sizes->{'medium'};

	return {
		ok => 1,
		on => $on,
		size => $size,
		width => $dim->[0],
		height => $dim->[1],
		status => $status,
		mood => $mood,
		character => $character,
		part => $part,
		data => $data,
		frame_inset => $frame_inset,
		shuffle_minutes => $shuffle_minutes,
		character_transition => $character_transition,
		relocate_transition => $relocate_transition,
		sizes => $sizes,
		surface => eval { JawnOS::Domain::Voice::voice_surface() } || 'desktop',
		greetings => eval { JawnOS::Domain::Voice::voice_companion_greetings() } || {},
		outfits => eval { JawnOS::Domain::Voice::voice_companion_outfits() } || [],
	};
}

# GET /manager/sound/wake/companion - the Android overlay's face. A small,
# transparent page with the same rig as the manager companion; `?state=1`
# is the reading the native window polls, so it never has to parse HTML.
sub action_53058 {
	my $c = shift;
	my $reading = companion_overlay_reading();
	# The page and its scripts must never be served from the Android
	# WebView's cache: a jawnos update brings the canvas renderer, and an old
	# overlay page would otherwise keep the SVG-only script list.
	$c->res->headers->cache_control('no-store, max-age=0');
	if ($c->param('state')) {
		$c->render(json => {
			ok => $reading->{'ok'},
			on => $reading->{'on'},
			size => $reading->{'size'},
			width => $reading->{'width'},
			height => $reading->{'height'},
			status => $reading->{'status'},
			mood => $reading->{'mood'},
			character => $reading->{'character'},
			surface => $reading->{'surface'},
			version => scalar(eval { &subs::jawn_version() } // ''),
		});
		return;
	}
	my %args = ($reading->{'part'} eq 'persona/character' && $reading->{'data'})
		? (character => $reading->{'data'}) : ();
	$c->render(template => 'persona/overlay', reading => $reading, face_args => \%args);
}

# POST /manager/sound/wake/look - the circled-area answer. A completed
# circle drawn while dragging the companion sends either accessibility text
# extracted from the nodes inside the shape (`text`, preferred when non-empty;
# the house Guide text role answers from that text without capturing the
# screen) or a cropped image (`image`, base64, captured on the client: the GTK
# widget's own screen grab, the Android manager page) or a region as fractions
# of the glass (`x`,`y`,`w`,`h` in 0..1; the WebUI, whose manager host's screen
# is grabbed here). Without text the house Vision role reads the crop. The
# caller puts the reply in the speech bubble. No usable text, image or region
# is an error the bubble shows, never a silent empty answer.
sub companion_look_crop {
	my ($grab, $fx, $fy, $fw, $fh, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# Crop the (already resized) server grab to the circled fractions, then
	# mask everything outside the drawn outline to black. Any failure is
	# undef (the caller errors): the full grab must never reach the vision
	# model in place of the area the person circled.
	my $w = defined $grab->{'width'} ? int($grab->{'width'}) : 0;
	my $h = defined $grab->{'height'} ? int($grab->{'height'}) : 0;
	return undef unless $w > 8 && $h > 8;
	my ($x, $y, $cw, $ch);
	$x = int($fx * $w); $y = int($fy * $h);
	$cw = int($fw * $w); $ch = int($fh * $h);
	$x = 0 if $x < 0; $y = 0 if $y < 0;
	$cw = $w - $x if $x + $cw > $w;
	$ch = $h - $y if $y + $ch > $h;
	return undef unless $cw >= 8 && $ch >= 8;
	my $conv = `command -v magick 2>/dev/null` =~ /\S/ ? 'magick' : (`command -v convert 2>/dev/null` =~ /\S/ ? 'convert' : '');
	return undef unless length $conv;
	# The outline in crop pixels: the client's polygon fractions, or an
	# ellipse polygon built from cx/cy/rx/ry fractions. A rectangle needs
	# no mask beyond the crop; any other shape with no usable outline
	# cannot be masked, so the look fails rather than leaking its corners.
	my @poly;
	my $shape = $opts->{'shape'} // '';
	if (ref $opts->{'poly'} eq 'ARRAY' && @{$opts->{'poly'}} >= 3) {
		for my $pt (@{$opts->{'poly'}}) {
			next unless ref $pt eq 'ARRAY' && @$pt >= 2;
			push @poly, [int($pt->[0] * $w) - $x, int($pt->[1] * $h) - $y];
		}
	}
	elsif (($shape eq 'circle' || $shape eq 'ellipse')
			&& defined $opts->{'cx'} && defined $opts->{'cy'}
			&& defined $opts->{'rx'} && defined $opts->{'ry'}
			&& $opts->{'rx'} > 0 && $opts->{'ry'} > 0) {
		for my $i (0 .. 47) {
			my $a = 2 * 3.14159265358979 * $i / 48;
			push @poly, [int(($opts->{'cx'} + $opts->{'rx'} * cos($a)) * $w) - $x,
				int(($opts->{'cy'} + $opts->{'ry'} * sin($a)) * $h) - $y];
		}
	}
	return undef if @poly && @poly < 3;
	return undef if !@poly && $shape ne 'square' && $shape ne 'rectangle';
	require File::Temp;
	require MIME::Base64;
	my $dir = File::Temp::tempdir('jawnos-look-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	return undef unless $dir && -d $dir;
	my $src = "$dir/src.webp";
	my $dst = "$dir/crop.webp";
	my $raw = MIME::Base64::decode_base64($grab->{'data'} // '');
	return undef unless length $raw;
	open(my $sfh, '>:raw', $src) or return undef;
	print $sfh $raw;
	close $sfh;
	my $run_cmd = sub {
		my ($args) = @_;
		return eval { &subs::subprocessor_command($args, { name => 'look crop', stdout => 'capture', stderr => 'stdout', warranty => '20s' }) };
	};
	my $cropped = "$dir/cropped.webp";
	$run_cmd->([$conv, $src, '-crop', "${cw}x${ch}+${x}+${y}", '+repage', $cropped]);
	return undef unless -s $cropped;
	my $final = $cropped;
	if (@poly) {
		my $draw = 'polygon ' . join(' ', map { sprintf('%d,%d', $_->[0], $_->[1]) } @poly);
		my $mask = "$dir/mask.png";
		$run_cmd->([$conv, '-size', "${cw}x${ch}", 'xc:black', '-fill', 'white', '-draw', $draw, $mask]);
		return undef unless -s $mask;
		$run_cmd->([$conv, $cropped, $mask, '-compose', 'CopyOpacity', '-composite',
			'-background', 'black', '-alpha', 'remove', '-alpha', 'off', $dst]);
		return undef unless -s $dst;
		$final = $dst;
	}
	my $resized = "$dir/resized.webp";
	$run_cmd->([$conv, $final, '-resize', '1024x1024>', $resized]);
	return undef unless -s $resized;
	$raw = '';
	if (open(my $cfh, '<:raw', $resized)) { local $/; $raw = <$cfh> // ''; close $cfh; }
	return undef unless length $raw;
	return { ok => 1, mime => 'image/webp', data => MIME::Base64::encode_base64($raw, ''), width => $cw, height => $ch };
}

sub action_53061 {
	my $c = shift;
	my $fail = sub {
		my ($err) = @_;
		$c->render(json => { ok => 0, error => ($err && length $err ? $err : 'I could not look at that area.') });
	};
	# The shape the person drew, whitelisted: it words the prompt and, on the
	# fraction path, decides the mask. Direct-image clients (GTK, Android)
	# crop and mask on the device and only name the shape here.
	my $shape = (defined $c->param('shape') && !ref $c->param('shape')) ? $c->param('shape') . '' : '';
	$shape = 'circle' unless $shape =~ /^(circle|ellipse|square|rectangle)$/;
	my $shape_words = $shape eq 'ellipse' ? 'an oval (ellipse)' : "a $shape";
	my $trim = sub {
		my ($v, $max) = @_;
		return '' unless defined $v && !ref $v;
		my $s = "$v";
		$s =~ s/^\s+|\s+$//g;
		if (defined $max && $max > 0 && length($s) > $max) {
			$s = substr($s, 0, $max);
			$s =~ s/\s+$//;
		}
		return $s;
	};
	# Accessibility text visible inside the circled shape, sent by clients that
	# have it. Any non-empty text wins over an image/region capture.
	my $raw_text = $trim->($c->param('text'), 0);
	my $circle_text = $trim->($raw_text, 10000);
	my $op = $trim->($c->param('op'), 30);
	$op = lc $op;
	$op = 'detect' unless length $op;

	my $num = sub {
		my ($v, $d) = @_;
		my $n = defined $v ? $v + 0 : $d;
		$n = $d unless $n == $n;    # NaN guard without a module
		return $n < 0 ? 0 : ($n > 1 ? 1 : $n);
	};
	# Capture the image/region without calling a model. Returns the source and
	# the base64 image; errors use the same wording the detect route has always
	# used. `$keep_mime` keeps a data-URI mime for op=capture/read/translate; the
	# old detect route has always handed Vision image/png.
	my $capture_image = sub {
		my ($keep_mime) = @_;
		my $image = $c->param('image') // '';
		if (defined $image && !ref $image && $image =~ /\S/) {
			my $mime = 'image/png';
			if ($image =~ s{^data:(image/[^;]+);base64,}{}) {
				$mime = lc $1;
			}
			require MIME::Base64;
			my $raw = eval { MIME::Base64::decode_base64($image) } // '';
			return { error => 'that snapshot was not readable' } unless length($raw) >= 100;
			return { error => 'that snapshot is too large' } if length($raw) > 8 * 1024 * 1024;
			return {
				source => 'image',
				mime   => $keep_mime ? $mime : 'image/png',
				data   => MIME::Base64::encode_base64($raw, ''),
			};
		}
		my $fx = $num->($c->param('x'), 0);
		my $fy = $num->($c->param('y'), 0);
		my $fw = $num->($c->param('w'), 0);
		my $fh = $num->($c->param('h'), 0);
		return { error => 'circle that area again - I did not get a region to look at' }
			unless $fw > 0.01 && $fh > 0.01;
		my $grab = eval { &subs::coding_screen_grab({}) } || { ok => 0, error => 'screen capture failed' };
		return { error => ($grab->{'error'} // 'screen capture failed on this machine') }
			unless ref $grab eq 'HASH' && $grab->{'ok'};
		my %opts = (shape => $shape);
		my $poly_raw = (defined $c->param('poly') && !ref $c->param('poly')) ? "$c->param('poly')" : '';
		my @poly;
		for my $pair (split /;/, $poly_raw) {
			if ($pair =~ /^\s*([0-9]*\.?[0-9]+)\s*,\s*([0-9]*\.?[0-9]+)\s*$/) {
				push @poly, [$1 + 0, $2 + 0];
			}
		}
		$opts{'poly'} = \@poly if @poly >= 3;
		$opts{'cx'} = $num->($c->param('cx'), -1);
		$opts{'cy'} = $num->($c->param('cy'), -1);
		$opts{'rx'} = $num->($c->param('rx'), 0);
		$opts{'ry'} = $num->($c->param('ry'), 0);
		my $cropped = companion_look_crop($grab, $fx, $fy, $fw, $fh, \%opts);
		return { error => 'I could not crop to that shape just now - draw it again' }
			unless ref $cropped eq 'HASH' && $cropped->{'ok'} && length($cropped->{'data'} // '');
		return {
			source => 'region',
			mime   => ($cropped->{'mime'} || 'image/webp'),
			data   => $cropped->{'data'},
			width  => $cropped->{'width'},
			height => $cropped->{'height'},
		};
	};
	my $speak_allowed = sub {
		return eval { &subs::guide_speech_allowed('answer') } ? 1 : 0;
	};
	# Transcribe the visible text inside the crop with the Vision role, for
	# op=read and as the first step of op=translate on a picture. A transcript is
	# text only - no description - and capped at 4000 characters.
	my $transcribe = sub {
		my ($cap) = @_;
		my ($reply, $err);
		eval {
			($reply, $err) = &subs::ai_chat_role(
				'visual_assistant',
				[ { role => 'system', content => 'You transcribe all visible text inside an area the person circled on a computer screen. Output only the text exactly as it appears; do not describe the picture.' },
				  { role => 'user', content => "The person drew $shape_words around part of their screen. Everything outside the shape is blacked out. Transcribe all visible text inside that shape exactly, in reading order. Do not describe anything; output only the text.",
				    images => [ { data => $cap->{'data'}, mime => ($cap->{'mime'} || 'image/png') } ] } ],
				&subs::ai_role_thinking_effective('visual_assistant')
			);
			1;
		} or do { $err = "$@" unless length($err // ''); };
		$reply = defined $reply ? "$reply" : '';
		$reply =~ s/^\s+|\s+$//g;
		if (length($reply) > 4000) {
			$reply = substr($reply, 0, 4000);
			$reply =~ s/\s+$//;
		}
		return (undef, (length($err // '') ? $err : 'the vision model returned nothing')) unless length $reply;
		return ($reply, undef);
	};

	if ($op eq 'capture') {
		my $speak = $speak_allowed->();
		if (length $circle_text) {
			$c->render(json => {
				ok => 1, kind => 'text', text => $circle_text,
				source => 'text', shape => $shape, speak => $speak,
			});
			return;
		}
		my $cap = $capture_image->(1);
		return $fail->($cap->{'error'}) if $cap->{'error'};
		my $image = { mime => $cap->{'mime'}, data => $cap->{'data'} };
		$image->{'width'} = $cap->{'width'} + 0 if defined $cap->{'width'};
		$image->{'height'} = $cap->{'height'} + 0 if defined $cap->{'height'};
		$c->render(json => {
			ok => 1, kind => 'image', image => $image,
			source => $cap->{'source'}, shape => $shape, speak => $speak,
		});
		return;
	}

	if ($op eq 'read') {
		my $speak = $speak_allowed->();
		my $text;
		if (length $raw_text) {
			$text = $raw_text;
		}
		else {
			my $cap = $capture_image->(1);
			return $fail->($cap->{'error'}) if $cap->{'error'};
			my ($reply, $err) = $transcribe->($cap);
			return $fail->($err) unless length $reply;
			$text = $reply;
		}
		$c->render(json => { ok => 1, text => $text, kind => 'read', speak => $speak });
		return;
	}

	if ($op eq 'translate') {
		my $source_text;
		if (length $raw_text) {
			$source_text = $raw_text;
		}
		else {
			my $cap = $capture_image->(1);
			return $fail->($cap->{'error'}) if $cap->{'error'};
			my ($reply, $err) = $transcribe->($cap);
			return $fail->($err) unless length $reply;
			$source_text = $reply;
		}
		my $to = $trim->($c->param('to'), 0);
		unless (length $to) {
			$to = eval { &subs::language() };
			$to = 'en' unless defined $to && !ref $to && length $to;
		}
		my $res = eval { &subs::translate_engine({ to => $to, text => $source_text, any_source => 1 }) } || {};
		return $fail->(ref $res eq 'HASH' && $res->{'error'} ? $res->{'error'} : 'I could not translate that.')
			unless ref $res eq 'HASH' && $res->{'ok'};
		my $out = $res->{'translation'};
		$out = $res->{'translations'}->{$source_text}
			if (!defined $out || !length $out) && ref $res->{'translations'} eq 'HASH';
		$out = '' unless defined $out;
		return $fail->('I could not translate that.') unless length $out;
		my $to_name = $res->{'to'};
		$to_name = (ref $to_name eq 'HASH') ? ($to_name->{'name'} || $to_name->{'code'} || $to) : $to_name;
		$to_name = $to unless defined $to_name && !ref $to_name && length $to_name;
		$c->render(json => {
			ok => 1, text => $out, translation => $out,
			source_text => $source_text, to => $to_name, kind => 'translate',
		});
		return;
	}

	if ($op ne 'detect') {
		$fail->('I could not look at that area.');
		return;
	}

	if (length $circle_text) {
		my $ask = "The person drew $shape_words around part of their screen. This is the text visible inside that shape:\n\n"
			. $circle_text
			. "\n\nName the window, app or page from that text, describe what it shows concisely, and transcribe its key visible words exactly. Be factual; do not invent any text that is not in the text above.";
		my ($reply, $err);
		eval {
			($reply, $err) = &subs::ai_chat_role(
				'help_assistant',
				[ { role => 'system', content => 'You answer what is inside an area the person circled on their screen using only the text visible inside that shape, not a picture. Name the window, app or page from the text, describe or transcribe what it shows concisely, and never invent text.' },
				  { role => 'user', content => $ask } ],
				&subs::ai_role_thinking_effective('help_assistant')
			);
			1;
		} or do { $err = "$@" unless length($err // ''); };
		$reply = defined $reply ? "$reply" : '';
		$reply =~ s/^\s+|\s+$//g;
		if (length $reply > 1500) { $reply = substr($reply, 0, 1500) . '...'; }
		return $fail->(length($err // '') ? $err : 'the text model returned nothing') unless length $reply;
		$c->render(json => { ok => 1, text => $reply });
		return;
	}
	my $cap = $capture_image->(0);
	return $fail->($cap->{'error'}) if $cap->{'error'};
	my $grab = { ok => 1, mime => $cap->{'mime'}, data => $cap->{'data'} };
	my $question = (defined $c->param('question') && !ref $c->param('question')) ? $c->param('question') . '' : '';
	$question =~ s/^\s+|\s+$//g;
	$question = "The person drew $shape_words around part of their screen. Everything outside the shape is blacked out. Say only what is inside the shape: name the window, app or page, describe what it shows, and transcribe the key visible words exactly. Be concise and factual; do not guess text you cannot read."
		unless length $question;
	my ($text, $err);
	eval {
		($text, $err) = &subs::ai_chat_role(
			'visual_assistant',
			[ { role => 'system', content => 'You look at a cropped area of a computer screen that the person circled and report exactly what is visible there. Be concise and factual.' },
			  { role => 'user', content => $question,
			    images => [ { data => $grab->{'data'}, mime => ($grab->{'mime'} || 'image/png') } ] } ],
			&subs::ai_role_thinking_effective('visual_assistant')
		);
		1;
	} or do { $err = "$@" unless length($err // ''); };
	$text = defined $text ? "$text" : '';
	$text =~ s/^\s+|\s+$//g;
	if (length $text > 1500) { $text = substr($text, 0, 1500) . '...'; }
	return $fail->(length($err // '') ? $err : 'the vision model returned nothing') unless length $text;
	$c->render(json => { ok => 1, text => $text });
}

# POST /manager/sound/wake/surface - choose where this machine shows Jawn:
# the in-page WebUI companion, the native desktop overlay, or adaptive (the
# page while its window is in front, the native overlay when it is not). The
# setting is per-machine; the marker file is what the desktop app reads at
# launch.
sub action_53059 {
	my $c = shift;
	my $requested = $c->param('surface') // '';
	my $surface = ($requested eq 'webui' || $requested eq 'adaptive')
		? $requested : 'desktop';
	my $ok = eval {
		&subs::setting_setter({
			app => 'health',
			setting => 'thejawn_companion_surface',
			value => $surface,
		});
		# The page surface and adaptive both need the page companion on, even
		# if the Health pill had it off while the overlay was the surface.
		&subs::setting_setter({
			app => 'health',
			setting => 'thejawn_companion',
			value => 'on',
		}) if $surface ne 'desktop';
		1;
	};
	JawnOS::Domain::Voice::voice_surface_mark($surface);
	if ($surface eq 'webui') {
		eval { JawnOS::Domain::Voice::voice_widget_stop() };
	}
	else {
		# Adaptive keeps the overlay alive so it can take the glass the moment
		# the page loses focus.
		eval { JawnOS::Domain::Voice::voice_widget_start() };
	}
	my $running = eval { JawnOS::Domain::Voice::voice_widget_running() } || 0;
	$c->render(json => {
		ok => $ok ? 1 : 0,
		surface => $surface,
		widget_running => $running ? 1 : 0,
	});
}

# POST /manager/sound/wake/chat - the native overlay asks the page to open the
# Guide chat. One generic frame, aimed at this machine's page when the widget
# knows its paired device; the page owns the panel and its position.
sub action_53060 {
	my $c = shift;
	my $device = $c->param('device_uuid') || $c->session('device_uuid') || '';
	$device = '' unless $device =~ /^[A-Za-z0-9]{8,64}$/;
	my $action = $c->param('action') || '';
	$action = 'open' unless $action eq 'toggle';
	my %frame = (
		type => 'chat',
		action => $action,
		timestamp => time(),
	);
	$frame{'target'} = $device if $device;
	&Websocket::send('server', \%frame);
	$c->render(json => { ok => 1 });
}

# POST /manager/sound/target - one target change from the Guide. A successful
# answer carries a fresh targets list, the same way /manager/sound/app carries
# the Apps reading, so the caller updates from one response. Always JSON.
sub action_53039 {
	my $c = shift;
	my $result = eval {
		&subs::sound_target_set({
			device  => $c->param('device'),
			channel => $c->param('channel'),
			kind    => $c->param('kind'),
			id      => $c->param('id'),
			volume  => $c->param('volume'),
			delta   => $c->param('delta'),
			muted   => $c->param('muted'),
			level   => $c->param('level'),
		});
	};
	$result = { ok => 0, error => 'the sound could not be set' } unless ref $result eq 'HASH';
	if ($result->{'ok'}) {
		my $targets = eval { &subs::sound_targets({ device => $c->param('device') }) };
		$result = { %{$targets}, %{$result} } if ref $targets eq 'HASH';
	}
	$c->render(json => $result);
}

# A `channels` field as a list of device inputs: `0,1` or `[0,1]`. The engine
# refuses an input the device does not have; this only refuses a shape that
# could never be a channel list, and a duplicate that would monitor one input
# twice.
sub sound_monitor_channels {
	my ($value) = @_;
	$value = '0' unless defined $value && length $value;
	$value =~ s/\A\s+|\s+\z//g;
	my @parts;
	if ($value =~ /\A\[/) {
		my $decoded = eval { decode_json($value) };
		return ('channels must be a JSON array of input numbers', undef)
			unless ref $decoded eq 'ARRAY';
		@parts = @$decoded;
	}
	else {
		@parts = split /,/, $value;
		for my $part (@parts) {
			$part =~ s/\A\s+|\s+\z//g;
		}
	}
	@parts = grep { defined $_ && length $_ } @parts;
	return ('channels must name at least one input', undef) unless @parts;
	my (@channels, %seen);
	for my $part (@parts) {
		return ('channels must be whole input numbers between 0 and 31', undef)
			unless $part =~ /\A\d+\z/ && $part <= 31;
		return ("channel $part is named twice", undef) if $seen{$part}++;
		push @channels, $part + 0;
	}
	return (undef, \@channels);
}

# A finite number in a range, with a default for an absent field. `undef` means
# the caller sent something that is not a number or is outside the range.
sub sound_monitor_number {
	my ($value, $default, $low, $high) = @_;
	return $default unless defined $value && length $value;
	return undef
		unless $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	$value += 0;
	return undef unless $value == $value && ($value - $value) == 0;
	return undef if $value < $low || $value > $high;
	return $value;
}

# GET /manager/sound/zones - the P6 audio zone nodes discovered over mDNS: an
# amp (class F) or the watch (class E) with its declared latency, buffer and
# state, plus whether the saved plan already names it as a zone sink. The
# browse is short (3 s unless timeout names one) so a page load does not hang.
sub action_53065 {
	my $c = shift;
	my $timeout = $c->param('timeout');
	$timeout = 3 unless defined $timeout && $timeout =~ /\A\d+\z/ && $timeout > 0 && $timeout <= 15;
	my $found = eval {
		&subs::audio_zone_discover({ timeout => $timeout, routed => 1, active => 1 });
	} || { ok => 0, error => 'the mDNS browse could not run', nodes => [], sinks => [] };
	my $plan = eval { &subs::audio_plan_read() } || {};
	my %saved = map { $_->{id} => 1 } grep { ($_->{kind} // '') eq 'zone' } @{ $plan->{sinks} || [] };
	for my $row (@{ $found->{sinks} || [] }) {
		$row->{in_plan} = $saved{ $row->{node} // '' } ? 1 : 0;
	}
	for my $node (@{ $found->{nodes} || [] }) {
		$node->{in_plan} = $saved{ $node->{id} // '' } ? 1 : 0;
	}
	$found->{plan_buses} = [ map { $_->{id} } @{ $plan->{buses} || [] } ];
	$found->{plan_zones} = [ map { $_->{id} } grep { ($_->{kind} // '') eq 'zone' } @{ $plan->{sinks} || [] } ];
	$c->render(json => $found);
}

# POST /manager/sound/zone - add one discovered zone node (the `node` JSON the
# browse returned) to the saved plan as a declared-latency `zone` sink with a
# route from `bus`, and save it through the plan's own write path. Adding the
# same node again replaces its sink in place and keeps one route per bus.
sub action_53066 {
	my $c = shift;
	my $raw = $c->param('node');
	my $bus = $c->param('bus');
	my $node = ref $raw eq 'HASH' ? $raw : eval { decode_json($raw) };
	unless (ref $node eq 'HASH') {
		$c->render(json => { ok => 0, error => 'a zone node is needed' });
		return;
	}
	my $entry = eval { &subs::audio_zone_plan_sink($node, $bus) };
	$entry = { ok => 0, error => 'the zone node could not be placed' } unless ref $entry eq 'HASH';
	unless ($entry->{ok}) {
		$c->render(json => $entry);
		return;
	}
	my $plan = eval { &subs::audio_plan_read() } || { sources => [], buses => [], sinks => [], routes => [] };
	my $id = $entry->{sink}{id};
	my $replaced = 0;
	for my $i (0 .. $#{ $plan->{sinks} || [] }) {
		if (($plan->{sinks}[$i]{id} // '') eq $id) {
			$plan->{sinks}[$i] = $entry->{sink};
			$replaced = 1;
			last;
		}
	}
	push @{ $plan->{sinks} }, $entry->{sink} unless $replaced;
	if ($entry->{route}) {
		my $have = grep {
			($_->{from} // '') eq $entry->{route}{from} && ($_->{to} // '') eq $entry->{route}{to}
		} @{ $plan->{routes} || [] };
		push @{ $plan->{routes} }, $entry->{route} unless $have;
	}
	my $saved = eval { &subs::audio_plan_write($plan) };
	$saved = { ok => 0, error => 'the plan could not be saved' } unless ref $saved eq 'HASH';
	$saved->{zone} = $entry->{sink};
	$c->render(json => $saved);
}

1;
