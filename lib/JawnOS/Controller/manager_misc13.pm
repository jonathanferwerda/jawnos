package Manager;

# manager_misc13: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# GET /manager/say_it
sub action_42585 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $words = $c->param('words');
	my $voice = $c->param('voice');
	&subs::say_it($words, $voice);
	$c->render(text => 'said ' . &subs::html_text($words));
	&Websocket::send('server', { json => { type => 'command', command => 'say_it', params => $words, timestamp => $timestamp } });
}

# POST /manager/teletype/enable_tty
sub action_42985 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $enabled = $c->param('enabled');
	my $chip_id = $c->param('chip_id');
	my $saved_enabled = &subs::setting_grabber({ app => $edt, setting => 'enabled', subsetting => $chip_id });
	if ($saved_enabled == 1) {
		$saved_enabled = 0;
	}
	else {
		$saved_enabled = 1;
	}
	my $set = &subs::setting_setter({ app => $edt, setting => 'enabled', value => $saved_enabled, timstamp => $timestamp, subsetting => $chip_id });
	$c->render(json => { enabled => $saved_enabled });
}

# GET /manager/teletype/wifi_update
sub action_43001 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $chip_id = $c->param('chip_id');
	my (undef, $json_wifi) = &subs::embedded_wifi_row($edt, $chip_id);
	$c->render(text => $json_wifi || '{}');
}

# POST /manager/teletype/appearance
sub action_43028 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $field = $c->param('field');
	my $value = $c->param('value');
	my $chip_id = $c->param('chip_id');
	my $op_d = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $op = eval { return decode_json $op_d } || {};
	if ($field =~ /colour/gi) {
		my $colour = $value;
		$colour =~ s/^#//gi;
		my @rgb = map $_ , unpack 'C*', pack 'H*', $colour;
		$op->{'__specs'}->{$field . '_rgb'} = \@rgb;
	}
	$op->{'__specs'}->{$field} = $value;
	delete $op->{$field};
	$op_d = encode_json $op;
	my $done = &subs::setting_setter({ app => $edt, setting => 'operator_door', value => $op_d, subsetting => $chip_id });
	$c->render(json => $done);

}

# POST /manager/teletype/wifi_config
sub action_43050 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $field = $c->param('field');
	my $value = $c->param('val');
	my $chip_id = $c->param('chip_id');
	my ($wifi) = &subs::embedded_wifi_row($edt, $chip_id);
	$wifi->{$field} = $value;
	my $json_wifi = encode_json &subs::embedded_wifi_seal($wifi);

	my $returner = &subs::setting_setter({ app => $edt, setting => 'wifi', value => $json_wifi, subsetting => $chip_id, device => 'all' });
	my $teletype = &subs::device_lister($timestamp, $edt);

	$c->render(json => $returner);
}

# POST /manager/teletype/wifi_update
sub action_43067 {
	my $c = shift;
	my $edt = $c->param('edt') || 'watch';
	my $timestamp = $c->param('timestamp');
	my $chip_id = $c->param('chip_id');
	# Prefer the Bluetooth bridge: this button exists to hand a device credentials
	# it does not have yet, so it usually cannot be reached over the network it is
	# trying to join. Read the stored wifi setting back and push it over BLE.
	my ($wifi) = &subs::embedded_wifi_row($edt, $chip_id);
	if ($wifi->{'ssid'} && !&subs::embedded_wifi_usable($wifi)) {
		$c->render(text => &subs::ui('5 GHz only; this device needs a 2.4 GHz network'));
		return;
	}
	if ($wifi->{'ssid'} && &subs::ble_push_available($edt, $chip_id)) {
		# Off the request: the client waits for the radio to acknowledge the write,
		# and a watch that has gone to sleep never does (see bluetooth_sender_async).
		&subs::bluetooth_sender_async({
			intent => 'com.jawn.president.bt.connect',
			chip_id => $chip_id,
			edt => $edt,
			message => { type => 'wifi', data => {
				ssid => $wifi->{'ssid'}, password => $wifi->{'password'},
				ap_ssid => $wifi->{'ap_ssid'}, ap_password => $wifi->{'ap_password'},
			} }
		});
		$c->render(text => 'pushed over bluetooth');
		return;
	}
	# else the device is on the network already: tell it to pull its own copy
	my $teletype = &subs::device_lister($timestamp, $edt, undef, $chip_id);
	# device_lister answers with the whole device array when the chip has no
	# neighbour row (a board that was never seen on the LAN, or whose only
	# sighting has lapsed). Dereferencing that as a hash was a 500; say plainly
	# that neither the link nor the network could reach it.
	if (ref $teletype ne 'HASH' || ($teletype->{'ip'} || '') !~ /^\d{1,3}(?:\.\d{1,3}){3}$/) {
		$c->render(text => 'not reachable: no live Bluetooth link and no network address');
		return;
	}
	my $wifi_url = 'http://' . $teletype->{'ip'} . ':' . $config->{'port'} . '/wifi_update';
	my $ua = Mojo::UserAgent->new();
	my $res = $ua->get($wifi_url)->result;
	$c->render(text => $res->body);
}

# A peer machine hands over one device-to-device relay envelope. The receiving
# manager sends it only if it may serve the target chip; it never fans it out
# again (from_mesh), so one relay cannot loop around the mesh.
# POST /manager/ble/relay
sub action_43851 {
	my $c = shift;
	my $relay = eval { decode_json($c->param('payload') || '') };
	my $ok = ($relay && ref $relay eq 'HASH') ? &subs::ble_relay_route($relay, { from_mesh => 1 }) : 0;
	$c->render(json => { ok => $ok ? 1 : 0 });
}

# A peer machine hands over one volume tap (a watch or deck out of its
# homebase's range reached it through a Pico). It is applied here and never
# fanned out again (relayed), so one tap cannot loop around the mesh. The route
# sits on the peer rail: the signed request proves the caller, exactly as the
# BLE relay route beside it relies on the peer rail.
# POST /manager/volume
sub action_45410 {
	my $c = shift;
	my $peer_sig = $c->param('signatorial') || '';
	my $peer_rm = $peer_sig ? &subs::db_select('remote_machines', undef, { signatorial => $peer_sig })->hash : undef;
	unless (($peer_rm && $peer_rm->{'pubkey'} && &subs::peer_verify($c, $peer_rm)) || &app_peer_ok($c)) {
		return $c->rendered(403);
	}
	my $result = &subs::volume_relay({
		id => $c->param('id'),
		to => $c->param('target'),
		data => { volume => $c->param('volume'), delta => $c->param('delta') },
	}, { relayed => 1 });
	$c->render(json => $result);
}

# GET /manager/past_life_recall
sub action_44615 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $direction = $c->param('direction');
	my $room_check = $c->param('room_check');
	my $report = {};
	my $query = 'select * from websockets where app= ? and timestamp < ? ORDER BY timestamp DESC LIMIT 1';
	my $results;
	if ($direction eq 'load') {
		$query = 'select * from websockets where app= ? and timestamp = ?';
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	elsif ($direction eq 'forget') {
		$query = 'delete from websockets where app= ? and timestamp = ?';
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	elsif ($direction eq 'ff') {
		$query = 'select * from websockets where app= ? and timestamp > ? order by timestamp ASC LIMIT 1';
		if ($room_check eq 'true') {
			$query = 'select * from websockets where app= ? and timestamp > ? and room is not null order by timestamp ASC LIMIT 1';
		}
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	elsif ($direction eq 'rew') {
		if ($room_check eq 'true') {
			$query = 'select * from websockets where app= ? and timestamp < ? and room is not null order by timestamp DESC LIMIT 1';
		}
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	my $rooms = $results->hashes;

	foreach my $room  ( @{$rooms} ) {
		my $drawings = &subs::db_query('select * from appointments where browser_tab_id=? and file is not null',$room->{'browser_tab_id'})->hashes;
		my $portfolio = [];
		foreach my $d ( @{$drawings} ) {
			my $files = eval { return decode_json $d->{'file'} } || [];
			foreach my $f ( grep { $_->{'type'} eq 'image' || $_->{'type'} eq 'video' } @{$files} ) {
				push @{$portfolio}, $f;
			}
		}

		my $lifetime = localtime( $room->{'timestamp'} / 1000 )->strftime('%a %B %d %Y %I:%M:%S%P');
		my $windows = eval { return decode_json $room->{'windows'} } || {};
		my $appt_count = scalar %{$windows};
		my $playbook = ($room->{'room'} || $room->{'browser_tab_id'} ) . "<br>$lifetime<br><br>";
	#	next unless scalar keys %{$windows} > 0;
		foreach my $w ( keys %{$windows} ) {
			$playbook .= '<span class="room_appt" app="' . $windows->{$w}->{'app'} . '">' . &subs::format_name($windows->{$w}->{'app'}) . '</span><br>';
		}
		$report = {
			room => $room->{'room'},
			timestamp => $room->{'timestamp'},
			user_agent => $room->{'user_agent'},
			lifetime => $lifetime,
			json_windows => $room->{'windows'},
			windows => $windows,
			appt_count => $appt_count,
			playbook => $playbook,
			browser_tab_id => $room->{'browser_tab_id'},
			portfolio => $portfolio
		};
	}

	$c->render(json => $report);
}

# GET /manager/marker
sub action_44680 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app') || 'marker';
	my $browser_tab_id = $c->param('browser_tab_id');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $q = &subs::db_query('select * from appointments where app = ? and file is not null', $app);
	my $drawings = $q->hashes;

	my $settings = &subs::settings_grabber({ app => 'marker' });

	my $contents = $c->render_to_string(
		template => 'marker',
		window_maker => 'yes',
		drawings => $drawings,
		settings => $settings
	);

	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'marker', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# POST /manager/snapshot_save
sub action_44701 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	unless (defined $timestamp && $timestamp =~ /\A\d{1,16}\z/) {
		return $c->render(json => { error => 'bad timestamp' }, status => 400);
	}
	my $app = &subs::unformat_name($c->param('app'));
	my $app_path = &subs::path_name($app);
	my $snapshot = $c->param('snapshot');
	my @snapshot = split ',', $snapshot;
	shift @snapshot;
	$snapshot = join ',', @snapshot;
	$snapshot = decode_base64($snapshot);
	my $folder = &subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } );
	my $location = &subs::home($folder) . '/' . $app_path;
	my $filename = $location . '/' . $timestamp . '.png';
	write_file($filename,$snapshot);
	my $jfile = encode_json [{ server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(8), type => 'image' }];
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		type => 'image',
		file => $jfile,
		uuid => &subs::random_string_creator(20),
		duration => '1'
	};
	&appointment_writer($c,$write);
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => &subs::session_suds($c) });

	$c->render(json => $write);
}

# POST /manager/marker/save
sub action_44729 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	unless (defined $timestamp && $timestamp =~ /\A\d{1,16}\z/) {
		return $c->render(json => { error => 'bad timestamp' }, status => 400);
	}
	my $marker = $c->param('marker');
	my $image = $c->param('img');
	my $paper = $c->param('paper');
	my $attach_uuid = $c->param('attach_uuid');
	my $app = &subs::unformat_name($c->param('app'));
	my $app_path = &subs::path_name($app);
	my $browser_tab_id = $c->param('browser_tab_id');
	my ($db,$database,$sql) = &subs::database_grabber();

	my @image = split ',', $image;
	shift @image;
	$image = join ',', @image;
	$image = decode_base64($image);

	# Save to appointment appends the picture to a record that already exists,
	# so the drawing is found where that record is read instead of arriving as
	# an appointment of its own. The file lives in the target app's folder and
	# the record's own file list names it.
	if ($attach_uuid) {
		my $target = &subs::db_select('appointments', undef, { uuid => $attach_uuid })->hash;
		return $c->render(json => { error => 'no such appointment' }, status => 404) unless $target;
		my $target_app = $target->{'app'} || $app;
		my $target_timestamp = $target->{'timestamp'} || $timestamp;
		my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $device });
		my $location = &subs::home($folder) . '/' . &subs::path_name($target_app);
		mkdir $location unless -d $location;
		my $filename = $location . '/' . $timestamp . '.png';
		write_file($filename, $image);
		my $files = eval { return decode_json $target->{'file'} } || [];
		$files = [ $files ] if ref $files eq 'HASH';
		push @{$files}, { server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(18), type => 'image' };
		&subs::db_update('appointments', { file => encode_json($files) }, { uuid => $attach_uuid });
		&subs::file_encrypter({ app => $target_app, timestamp => $target_timestamp, suds => &subs::session_suds($c) });
		return $c->render(json => { success => 1, attached => $attach_uuid, file => $filename });
	}
	my $folder = &subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } );
	my $location = &subs::home($folder) . '/' . $app_path;
	my $filename = $location . '/' . $timestamp . '.png';
	write_file($filename,$image);
	my $uuid = &subs::random_string_creator(20);
	my $jfile = encode_json [{ server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(18), type => 'image' }];
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		type => 'image',
		file => $jfile,
		uuid => $uuid,
		duration => '1',
		browser_tab_id => $browser_tab_id
	};
	&appointment_writer($c,$write);
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => &subs::session_suds($c) });

	my $q = &subs::db_query('select * from appointments where app = ? and file is not null',$app);
	my $drawings = $q->hashes;
	my $json = encode_json $drawings || [];
	$c->render(json => $json);
}

# POST /manager/marker/delete
sub action_44767 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $app = $c->param('app');
	my $server_time = $c->param('server_time');

	&delete_file({ app => $app, app_uuid => $app_uuid, file_uuid => $file_uuid });

	$c->render(text => 'ok');
}

# GET /manager/marker/gallery
# Marker's saved drawings are appointments whose file list names the picture;
# the drawings table this used to read was never written, so the gallery asks
# the real source. Each image is offered as a /file_open URL: that route owns
# the private-media rules and the session decryption, so a sealed drawing opens
# without this action touching (or copying) its bytes.
sub action_44779 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app') || 'marker');
	my $q = &subs::db_query('select * from appointments where app = ? and file is not null', $app);
	my @rows = $q ? @{ $q->hashes || [] } : ();
	my @drawings;
	foreach my $row ( @rows ) {
		my $files = eval { return decode_json $row->{'file'} } || [];
		# a row written by an older path may hold one entry rather than a list
		$files = [ $files ] if ref $files eq 'HASH';
		next unless ref $files eq 'ARRAY';
		# only a picture entry is a drawing: a video, a note or an entry with no
		# path contributes nothing to the gallery
		foreach my $fi ( @{$files} ) {
			next unless ref $fi eq 'HASH';
			my $path = $fi->{'f'} // $fi->{'file'};
			next unless defined $path && length $path;
			# the file's own extension is its type when the entry does not say;
			# the extension survives the .enc seal, so no decryption is needed
			my $name = $path;
			$name =~ s/\.enc$//i;
			$name =~ s{.*/}{};
			my $ext = ($name =~ /\.([^.]+)\z/) ? lc($1) : '';
			my $is_image = (($fi->{'type'} || '') eq 'image' || $ext =~ /\A(?:jpe?g|png|gif|webp|avif|bmp|tiff?)\z/) ? 1 : 0;
			next unless $is_image;
			# the drawing carries its save timestamp in its name (paper_<t>);
			# a record that attached it keeps its own timestamp, so read the
			# drawing's from the original name and fall back to the record
			my $drawing_timestamp = (defined $fi->{'of'} && length $fi->{'of'}) ? $fi->{'of'} : $path;
			$drawing_timestamp =~ s/\.enc$//i;
			$drawing_timestamp =~ s{.*/}{};
			$drawing_timestamp =~ s/\.[^.]*\z//;
			$drawing_timestamp = $row->{'timestamp'} // '' unless $drawing_timestamp =~ /\A\d{1,16}\z/;
			$drawing_timestamp = '' unless defined $drawing_timestamp;
			my $app_uuid = $row->{'uuid'};
			my $file_uuid = $fi->{'uuid'};
			my $query = 'file=' . url_escape($path) . '&app=' . url_escape($app) . '&timestamp=' . url_escape($drawing_timestamp);
			$query .= '&app_uuid=' . url_escape($app_uuid) if defined $app_uuid && length $app_uuid;
			$query .= '&file_uuid=' . url_escape($file_uuid) if defined $file_uuid && length $file_uuid;
			push @drawings, {
				app => $app,
				paper => 'paper_' . $drawing_timestamp,
				timestamp => $drawing_timestamp,
				server_time => (defined $fi->{'server_time'} && length $fi->{'server_time'}) ? $fi->{'server_time'} : $row->{'server_time'},
				uuid => defined $file_uuid ? $file_uuid : '',
				type => 'image',
				app_uuid => $app_uuid,
				file_uuid => $file_uuid,
				image => '/file_open?' . $query
			};
		}
	}
	# Marker's own Gallery button sends the window clock, not a drawing stamp,
	# so a timestamp that names no saved drawing must not blank the list. When
	# it does name one, that drawing alone is the answer.
	if (defined $timestamp && length $timestamp) {
		my @named = grep { $_->{'timestamp'} eq $timestamp } @drawings;
		@drawings = @named if @named;
	}
	# newest first, like the portfolio rail the drawing was saved from
	@drawings = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @drawings;
	my $returner = { app => $app, timestamp => $timestamp, drawings => \@drawings };
	$returner->{'html'} = '<h2>' . &subs::format_name($app) . '<div id="marker_exhibition">';
	foreach my $drawing ( @drawings ) {
		my $paper = $drawing->{'paper'};
		$returner->{'html'} .= '<img id="' . $paper . '" timestamp="' . $drawing->{'timestamp'} . '" class="paper huge_thumb ' . $paper . '" src="' . $drawing->{'image'} . '">';
		$returner->{'html'} .= '<button class="marker_delete ' . $paper . '_delete" server_time="' . $drawing->{'server_time'} . '" uuid="' . $drawing->{'uuid'} . '" timestamp="' . $drawing->{'timestamp'} . '" paper="' . $paper . '" app="' . $drawing->{'app'} . '" app_uuid="' . ($drawing->{'app_uuid'} // '') . '" file_uuid="' . ($drawing->{'file_uuid'} // '') . '" id="' . $paper . '_delete">D</button>';
	}
	$returner->{'html'} .= '</div>';
	$c->render(json => $returner);
}

# POST /manager/marker/session/save
sub action_44844 {
	my $c = shift;
	my $app = $c->param('app');
	$app = &subs::unformat_name($app) if $app;
	$app = 'marker' unless $app;
	my $layers = eval { return decode_json $c->param('layers') } || [];
	if (scalar @{$layers} == 0) {
		$c->render(json => { success => 0 });
		return;
	}
	my $session = {
		uuid => $c->param('session_uuid') || &subs::random_string_creator(20),
		name => $c->param('name') || 'session',
		app => $app,
		working => $c->param('working') ? 1 : 0,
		origin_uuid => $c->param('origin_uuid'),
		origin_name => $c->param('origin_name'),
		thumbnail => $c->param('thumbnail'),
		timestamp => $c->param('timestamp') || &subs::rightNow(),
		layers => $layers
	};
	&marker_session_store($session);
	$c->render(json => { success => 1, uuid => $session->{'uuid'}, sessions => &marker_sessions($app) });
}

# GET /manager/marker/session/list
sub action_44868 {
	my $c = shift;
	my $app = $c->param('app');
	$app = &subs::unformat_name($app) if $app;
	$c->render(json => { sessions => &marker_sessions($app) });
}

# GET /manager/marker/session/load
sub action_44874 {
	my $c = shift;
	my $session_uuid = $c->param('session_uuid');
	my $q = &subs::db_query('select * from cache where app = ? and context = ? and subcontext = ?', 'marker', 'sessions', $session_uuid);
	my $session = eval { return decode_sereal $q->hashes->[0]->{'data'} } || {};
	$c->render(json => $session);
}

# POST /manager/marker/session/delete
sub action_44881 {
	my $c = shift;
	my $session_uuid = $c->param('session_uuid');
	my $app = $c->param('app');
	$app = &subs::unformat_name($app) if $app;
	&subs::db_delete('cache', { app => 'marker', context => 'sessions', subcontext => $session_uuid });
	$c->render(json => { success => 1, sessions => &marker_sessions($app) });
}

# POST /manager/marker/ai/edit
# One AI edit (or drawing) of the drawing the browser sent. mode=image is the
# image-editing path: the picture travels as a data URL (or bare base64), so
# the model receives only the pixels and the prompt, and the bytes come back
# base64-encoded in the same shape the page reads. mode=text is the drawing
# path: a chat model answers with a JSON plan of Marker toolkit operations
# (marker_ai_toolkit) that the page plays back itself, so no picture comes
# back. Exactly one model is asked either way: the named one, else the first
# configured one (for text, the Guide's). The model's error is the answer when
# it fails.
sub action_44850 {
	my $c = shift;
	my $mode = lc($c->param('mode') || 'image');
	$mode = 'text' if $mode eq 'text' || $mode eq 'text_api' || $mode eq 'chat';
	$mode = 'image' unless $mode eq 'text';
	my $raw_nsfw = $c->param('nsfw');
	my $nsfw = (defined $raw_nsfw && !ref $raw_nsfw && $raw_nsfw
		&& $raw_nsfw !~ /\A(?:0|false|off|no)\z/i) ? 1 : 0;
	my $prompt = $c->param('prompt');
	$prompt = '' unless defined $prompt;
	$prompt =~ s/\A\s+//;
	$prompt =~ s/\s+\z//;
	if (!length $prompt) {
		$c->render(json => { ok => 0, error => $mode eq 'text'
			? 'Describe the picture the AI should draw.'
			: 'Tell me how the AI should change the drawing.' });
		return;
	}

	my $mime = $c->param('mime') || 'image/png';
	my $image = $c->param('image');
	if (defined $image && $image =~ /\Adata:([^;,]+)?;base64,(.*)\z/s) {
		$mime = $1 || $mime;
		$image = $2;
	}
	$image =~ s/\s+//g if defined $image;
	if ($mode eq 'text') {
		# the text path draws with its own model; the crop is only a reference
		# for a model that can see pictures, so a missing or odd crop is fine
		my $model = $c->param('model');
		$model = '' unless defined $model && !ref $model;
		$model =~ s/\A\s+|\s+\z//g;
		if (!length $model) {
			($model) = &subs::ai_role_models('help_assistant');
			$model = '' unless defined $model && !ref $model;
		}
		if (!length $model) {
			$c->render(json => { ok => 0, error => 'No drawing model is set (Configure, Plat, AI, Help guide).' });
			return;
		}
		if ($nsfw && !&subs::ai_model_nsfw_allowed($model)) {
			$c->render(json => { ok => 0, error => 'That model is not marked for NSFW content. Turn NSFW off or pick an NSFW model (Configure, Plat, AI, NSFW models).' });
			return;
		}
		my $previous = $c->param('previous_ops');
		$previous = undef unless defined $previous && !ref $previous && length $previous && length($previous) <= 400_000;
		my $clean_image = (defined $image && length $image && $image =~ /\A[A-Za-z0-9+\/=]+\z/ && length($image) <= 16_000_000)
			? $image : undef;
		my ($ops, $err) = &subs::ai_marker_draw({
			prompt       => $prompt,
			model        => $model,
			width        => $c->param('width'),
			height       => $c->param('height'),
			image        => $clean_image,
			mime         => $mime,
			previous_ops => $previous,
		});
		if (ref $ops eq 'ARRAY' && scalar @{$ops}) {
			$log->info('Marker AI draw: ' . $model . ' answered ' . scalar(@{$ops}) . ' ops') if $log;
			$c->render(json => {
				ok    => 1,
				mode  => 'text',
				ops   => $ops,
				model => $model,
			});
			return;
		}
		$log->info('Marker AI draw: ' . $model . ' failed') if $log;
		$c->render(json => { ok => 0, error => ($err || 'The model did not answer.') });
		return;
	}

	# One click bills one provider: the model the request names, else the house's
	# Image generation role (the model Pen generates with), else its Image
	# editing role, and never a backup after a failure.
	my $model = $c->param('model');
	$model = '' unless defined $model && !ref $model;
	$model =~ s/\A\s+|\s+\z//g;
	if (!length $model) {
		($model) = &subs::ai_role_models('text_to_image_assistant');
		$model = '' unless defined $model && !ref $model;
	}
	if (!length $model) {
		($model) = &subs::ai_role_models('image_edit_assistant');
		$model = '' unless defined $model && !ref $model;
	}
	if (!length $model) {
		$c->render(json => { ok => 0, error => 'No image model is set (Configure, Plat, Image generation or Image editing).' });
		return;
	}
	if ($nsfw && !&subs::ai_model_nsfw_allowed($model)) {
		$c->render(json => { ok => 0, error => 'That model is not marked for NSFW content. Turn NSFW off or pick an NSFW model (Configure, Plat, AI, NSFW models).' });
		return;
	}
	# A text-to-image model (Cloudflare's Flux/Phoenix, for instance) takes no
	# picture to start from: ask it for the picture in words and let the page
	# fit the answer onto a new layer. A model that can edit keeps the
	# image-to-image path below.
	my $real = $model; $real =~ s/^[a-z][a-z0-9_]*:(.+)$/$1/;
	my @caps = eval { &subs::ai_model_caps_by_name($real) };
	my $generates_only = (grep { $_ eq 'image' } @caps) && !(grep { $_ eq 'image-edit' } @caps);
	if ($generates_only) {
		my ($bytes, $rmime, $err) = &subs::ai_text_to_image({ prompt => $prompt, model => $model });
		if (defined $bytes && length $bytes) {
			my $out_mime = $rmime || 'image/png';
			$log->info('Marker AI generate: ' . $model . ' answered ' . length($bytes) . ' bytes') if $log;
			$c->render(json => {
				ok    => 1,
				kind  => 'generate',
				fit   => 'contain',
				image => 'data:' . $out_mime . ';base64,' . b64_encode($bytes),
				mime  => $out_mime,
				model => $model,
			});
			return;
		}
		$log->info('Marker AI generate: ' . $model . ' failed') if $log;
		$c->render(json => { ok => 0, error => ($err || 'The image model did not answer.') });
		return;
	}

	if (!defined $image || !length $image || $image !~ /\A[A-Za-z0-9+\/=]+\z/) {
		$c->render(json => { ok => 0, error => 'Send the picture to edit.' });
		return;
	}
	if (length($image) > 16_000_000) {
		$c->render(json => { ok => 0, error => 'That picture is too large to edit.' });
		return;
	}

	my $strength = $c->param('strength');
	if (defined $strength && length $strength && $strength =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)\z/) {
		$strength = 0.05 if $strength < 0.05;
		$strength = 0.95 if $strength > 0.95;
	}
	else {
		$strength = 0.65;
	}
	my $width = $c->param('width');
	my $height = $c->param('height');

	my ($bytes,$rmime,$err) = &subs::ai_image_edit({
		prompt => $prompt,
		image => $image,
		mime => $mime,
		strength => $strength,
		width => $width,
		height => $height,
		model => $model
	});
	if (defined $bytes && length $bytes) {
		my $out_mime = $rmime || $mime;
		$log->info('Marker AI edit: ' . $model . ' answered ' . length($bytes) . ' bytes') if $log;
		$c->render(json => {
			ok => 1,
			image => 'data:' . $out_mime . ';base64,' . b64_encode($bytes),
			mime => $out_mime,
			model => $model
		});
		return;
	}

	$log->info('Marker AI edit: ' . $model . ' failed') if $log;
	$c->render(json => { ok => 0, error => ($err || 'The image model did not answer.') });
}

# POST /manager/marker/ai/ask
# Ask the open Marker window to change the drawing. The server cannot read the
# canvas, so it names the change and lets the page run its own edit: the page
# posts the pixels it is showing to /manager/marker/ai/edit. Only a tab showing
# Marker acts; the channel is the app's own, and the handler ignores a hidden
# tab. The strength may arrive as a fraction (0.05 to 0.95) or as the slider's
# own integer (5 to 95); both normalize to the slider's 5 to 95.
sub action_44851 {
	my $c = shift;
	my $prompt = $c->param('prompt');
	$prompt = '' unless defined $prompt;
	$prompt =~ s/\A\s+//;
	$prompt =~ s/\s+\z//;
	if (!length $prompt) {
		$c->render(json => { ok => 0, error => 'Tell me how the AI should change the drawing.' });
		return;
	}
	$prompt = substr($prompt, 0, 1000) if length($prompt) > 1000;

	my $strength = 65;
	my $raw = $c->param('strength');
	if (defined $raw && length $raw && $raw =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)\z/) {
		$raw += 0;
		$raw = $raw * 100 if $raw <= 1;
		$raw = int($raw + 0.5);
		$raw = 5 if $raw < 5;
		$raw = 95 if $raw > 95;
		$strength = $raw;
	}

	my $js = &Websocket::console_command('markerAction', 'ai_edit', $prompt, $strength);
	&Websocket::send('marker', { console => $js });
	$c->render(json => { ok => 1, action => 'ai_edit', prompt => $prompt, strength => $strength });
}

# GET /manager/marker/ai/models
# The models the house lists for Marker's AI fold, grouped the way the picker
# shows them: image-editing models for Image generation, chat models (with the
# Guide's model as the default) for Text API. Read-only, and model names and
# provider labels only: it never carries a key. A provider whose key is not
# entered is still listed, marked not ready, so the person can see what
# Configure would unlock rather than an empty fold. A configured model the
# catalogue does not carry (a custom value) is offered as its own small group,
# so the current setting stays visible. A catalogue that cannot be read answers
# an empty list, never a 500.
sub action_44852 {
	my $c = shift;
	my ($image_gen) = &subs::ai_role_models('text_to_image_assistant');
	$image_gen = '' unless defined $image_gen && !ref $image_gen;
	my ($configured) = &subs::ai_role_models('image_edit_assistant');
	$configured = '' unless defined $configured && !ref $configured;
	my $image_default = length($image_gen) ? $image_gen : $configured;
	my ($guide_model) = &subs::ai_role_models('help_assistant');
	$guide_model = '' unless defined $guide_model && !ref $guide_model;

	# The catalogue probes every provider's model list, which is slow and not
	# worth repeating on every Marker open. Cache the model groups, not the
	# readiness or the configured pick: a key entered or a role changed takes
	# effect on the next request, while the expensive lists live for six hours.
	# A failed or empty catalogue is kept for five minutes only, so a provider
	# that was briefly unreachable does not hide its models for the afternoon.
	my $now = &subs::rightNow();
	my $signature = eval { &subs::ai_catalogue_signature() } || '';
	my $full_ttl = 6 * 60 * 60 * 1000;
	my $empty_ttl = 5 * 60 * 1000;
	our %ready;

	my $groups_for = sub {
		my ($cap, $key) = @_;
		my $cache_key = $key . '|' . $signature;
		my @groups;
		my $fresh = 0;
		my $cached = eval {
			&subs::cache_get({
				app        => 'mail',
				context    => 'marker_ai_models',
				subcontext => $cache_key,
			});
		};
		if (ref $cached eq 'HASH' && ref $cached->{'groups'} eq 'ARRAY' && defined $cached->{'at'}) {
			my $age = $now - $cached->{'at'};
			my $ttl = defined $cached->{'ttl'} ? $cached->{'ttl'} : $full_ttl;
			$fresh = 1 if $age >= 0 && $age < $ttl;
			@groups = @{ $cached->{'groups'} } if $fresh;
		}
		if (!$fresh) {
			my $catalogue = eval { &subs::ai_model_catalogue($cap) };
			$catalogue = [] unless ref $catalogue eq 'ARRAY';
			foreach my $group ( @{$catalogue} ) {
				next unless ref $group eq 'HASH';
				my $gid = $group->{'id'} || '';
				my @models;
				foreach my $m ( @{ ref $group->{'models'} eq 'ARRAY' ? $group->{'models'} : [] } ) {
					next unless ref $m eq 'HASH';
					my $value = $m->{'value'};
					next unless defined $value && !ref $value && length $value;
					my $name = (defined $m->{'name'} && !ref $m->{'name'} && length $m->{'name'}) ? $m->{'name'} : $value;
					push @models, {
						value => $value,
						name  => $name,
						caps  => [ @{ ref $m->{'caps'} eq 'ARRAY' ? $m->{'caps'} : [] } ],
						paid  => $m->{'paid'} ? 1 : 0,
						trial => $m->{'trial'} ? 1 : 0,
					};
				}
				next unless @models;
				push @groups, {
					id     => $gid,
					label  => $group->{'label'} || $gid,
					models => \@models,
				};
			}
			my $ttl = @groups ? $full_ttl : $empty_ttl;
			eval {
				&subs::cache_set({
					app        => 'mail',
					context    => 'marker_ai_models',
					subcontext => $cache_key,
					warranty   => (@groups ? '-6h' : '-5m'),
				}, { at => $now, ttl => $ttl, groups => \@groups });
			};
		}
		return \@groups;
	};

	# The Image generation list holds both catalogues: the text-to-image models
	# (the free Cloudflare Flux/Phoenix ones and the Alibaba image models) and the
	# image-editing ones, merged by provider and model, each row keeping its caps
	# so the page knows whether it edits the drawing or generates a new picture.
	my $merge_groups = sub {
		my (@sets) = @_;
		my (@order, %by_id);
		foreach my $set (@sets) {
			foreach my $group ( @{ ref $set eq 'ARRAY' ? $set : [] } ) {
				next unless ref $group eq 'HASH';
				my $gid = $group->{'id'} || '';
				if (!exists $by_id{$gid}) {
					$by_id{$gid} = { id => $gid, label => $group->{'label'} || $gid, models => [], seen => {} };
					push @order, $gid;
				}
				my $dst = $by_id{$gid};
				$dst->{'label'} = $group->{'label'} if defined $group->{'label'} && length $group->{'label'};
				foreach my $m ( @{ ref $group->{'models'} eq 'ARRAY' ? $group->{'models'} : [] } ) {
					next unless ref $m eq 'HASH';
					my $value = $m->{'value'};
					next unless defined $value && !ref $value && length $value;
					if (exists $dst->{'seen'}{$value}) {
						my $orig = $dst->{'models'}->[ $dst->{'seen'}{$value} ];
						my %caps = map { $_ => 1 } ( @{ $orig->{'caps'} || [] }, @{ $m->{'caps'} || [] } );
						$orig->{'caps'} = [ sort keys %caps ];
						$orig->{'paid'} = 1 if $m->{'paid'};
						$orig->{'trial'} = 1 if $m->{'trial'};
					}
					else {
						push @{ $dst->{'models'} }, {
							value => $value,
							name  => (defined $m->{'name'} && !ref $m->{'name'} && length $m->{'name'}) ? $m->{'name'} : $value,
							caps  => [ @{ ref $m->{'caps'} eq 'ARRAY' ? $m->{'caps'} : [] } ],
							paid  => $m->{'paid'} ? 1 : 0,
							trial => $m->{'trial'} ? 1 : 0,
						};
						$dst->{'seen'}{$value} = scalar @{ $dst->{'models'} } - 1;
					}
				}
			}
		}
		my @merged;
		foreach my $gid (@order) {
			my $g = $by_id{$gid};
			next unless scalar @{ $g->{'models'} };
			push @merged, { id => $g->{'id'}, label => $g->{'label'}, models => $g->{'models'} };
		}
		return \@merged;
	};

	my $present = sub {
		my ($groups, $want) = @_;
		my $available = eval { &subs::ai_catalogue_available($groups) };
		%ready = ();
		if (ref $available eq 'ARRAY') {
			%ready = map { (($_->{'id'} || '') => 1) } grep { ref $_ eq 'HASH' } @{$available};
		}
		my @out;
		my %carries;
		foreach my $group ( @{$groups} ) {
			next unless ref $group eq 'HASH';
			my $gid = $group->{'id'} || '';
			my @models;
			foreach my $m ( @{ ref $group->{'models'} eq 'ARRAY' ? $group->{'models'} : [] } ) {
				next unless ref $m eq 'HASH';
				my $value = $m->{'value'};
				next unless defined $value && !ref $value && length $value;
				$carries{$value} = 1;
				my $row_name = (defined $m->{'name'} && !ref $m->{'name'} && length $m->{'name'}) ? $m->{'name'} : $value;
				my $row_caps = ref $m->{'caps'} eq 'ARRAY' ? [ @{$m->{'caps'}} ] : [];
				push @models, {
					value      => $value,
					name       => $row_name,
					caps       => $row_caps,
					ready      => $ready{$gid} ? 1 : 0,
					configured => ($want ne '' && $value eq $want) ? 1 : 0,
					paid       => $m->{'paid'} ? 1 : 0,
					trial      => $m->{'trial'} ? 1 : 0,
					label      => &subs::ai_model_choice_label({
						name => $row_name, caps => $row_caps,
						paid => ($m->{'paid'} ? 1 : 0), trial => ($m->{'trial'} ? 1 : 0),
					}),
				};
			}
			next unless @models;
			push @out, {
				id     => $gid,
				label  => $group->{'label'} || $gid,
				ready  => $ready{$gid} ? 1 : 0,
				models => \@models,
			};
		}
		# A configured model the catalogue does not carry is still offered, so the
		# current setting is visible and chosen even before Configure is opened.
		if ($want ne '' && !$carries{$want}) {
			unshift @out, {
				id     => 'configured',
				label  => &subs::ui('Configured model'),
				ready  => 1,
				models => [ {
					value      => $want,
					name       => $want,
					ready      => 1,
					configured => 1,
					paid       => 0,
				} ],
			};
		}
		return \@out;
	};

	my $image_groups = $merge_groups->(
		$groups_for->('image', 'image-v1'),
		$groups_for->('image-edit', 'v1'),
	);
	# The cached groups hold the capability guess, not the house NSFW models
	# list: mark it fresh on every request so adding or removing a model in
	# Configure -> Plat -> AI takes effect on the next open, like readiness.
	my $nsfw_list = eval { &subs::ai_model_nsfw() } || [];
	&subs::ai_model_nsfw_mark($image_groups, $nsfw_list);
	my $chat_groups = $groups_for->('chat', 'chat-v1');
	&subs::ai_model_nsfw_mark($chat_groups, $nsfw_list);
	my @out = @{ $present->($image_groups, $image_default) };
	my @text_out = @{ $present->($chat_groups, $guide_model) };

	$c->render(json => {
		ok              => 1,
		configured      => $image_default,
		groups          => \@out,
		guide_model     => $guide_model,
		text_configured => $guide_model,
		text_groups     => \@text_out,
	});
}

# GET /manager/marker/ai/toolkit
# The drawing toolkit the text model is given (marker_ai_toolkit): the verbs,
# their parameters and ranges, and the limits a plan is clamped to. Read-only,
# pure data, no key and no model call; it is the same catalogue the prompt
# renders and the validator enforces, offered so the Guide and tests can see it.
sub action_44853 {
	my $c = shift;
	$c->render(json => { ok => 1, toolkit => &subs::marker_ai_toolkit() });
}

# POST /manager/room_namer
sub action_44889 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $room_name = $c->param('room_name');
	my $app = $c->param('app');
	my $browser_tab_id = $c->param('browser_tab_id');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $uuid = &subs::random_string_creator(29);
	my $up = &subs::db_update('websockets', { room => $room_name }, { app => 'tab', browser_tab_id => $browser_tab_id });
	my $room = { browser_tab_id => $uuid, formatted_name => &subs::format_name($room_name), room_name => $room_name, timestamp => $timestamp };
	$c->render(json => $room);
}

# POST /manager/new_room
sub action_44901 {
	my $c = shift;
	my $uuid = &subs::random_string_creator(29);

	my $room = {
		timestamp => $c->param('timestamp'),
		room_name => $c->param('room_name'),
		app => $c->param('app'),
		browser_tab_id => $uuid
	};
	$c->render(json => $room);
}

# GET /manager/update_database
sub action_44913 {
	my $c = shift;
	$c->render('text' => 'no updates');
	&update_database($c);
}

# The code this machine is running: a content fingerprint of the source tree,
# plus the git commit when there is one. Lets any machine (or the device list)
# see whether a peer is on the same code - the remotes have no .git, so the
# fingerprint is what actually detects drift.
# GET /manager/version
sub action_44922 {
	my $c = shift;
	$c->render(json => &subs::code_revision());
}

# GET /manager/health
sub action_45064 {
	my $c = shift;
	unless (&health_allowed($c)) { $c->rendered(403); return; }
	# A peer asking us for a reading is alive: whatever silence earned a backoff
	# is over, so the next levels pass asks it again.
	my $signatorial = $c->param('signatorial');
	&subs::levels_peer_announced($signatorial);
	my $report = &health_report();
	# A connected tailnet can be one-way: the device's own engine answers its
	# address while no peer can dial in (the phone, 2026-12-07). tailnet_watch
	# asks a peer to settle that, and the peer answers by dialling the address
	# the caller's roster row advertises - never one the caller hands over - so
	# this can not become a port scanner. Only a 100.64/10 literal is probed.
	if (($c->param('probe') // '') eq 'yes' && defined $signatorial && length $signatorial) {
		my $rm = &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0];
		if ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)) {
			my $ip = $rm->{'tailnet_ip'} // '';
			$ip = $rm->{'ip'} // '' unless $ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$/;
			if ($ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$/) {
				my $port = $rm->{'port'};
				$port = 45545 unless defined $port && $port =~ /^\d+$/;
				$report->{'reach_tailnet'} = &subs::tailnet_reach_probe($ip, $port) ? 1 : 0;
				$report->{'reach_tailnet_ip'} = $ip;
			}
			else {
				$report->{'reach_tailnet'} = -1;
			}
		}
	}
	$c->render(json => $report);
}

# A peer's scheduled wake ends by pushing the row it would show for itself, so a
# handheld that is asleep for most of every four minutes still keeps its peers'
# Levels card current. The row is merged into this machine's cached snapshot and
# the embedded boards are rebuilt from the whole picture, exactly as a pull
# would leave it.
# POST /manager/health_report
sub action_45074 {
	my $c = shift;
	unless (&health_allowed($c)) { $c->rendered(403); return; }
	my $body = $c->req->json;
	unless (ref $body eq 'HASH') { $c->render(json => { ok => 0, error => 'bad body' }); return; }
	my $sig = $body->{'signatorial'} // '';
	unless ($sig =~ /^[0-9a-f]{32}$/) { $c->render(json => { ok => 0, error => 'bad signatorial' }); return; }
	# A signed peer may report only itself: the signature covers the query name,
	# not the body, so a peer naming another machine here would rename its row
	# in every monitor's Levels card.
	my $peer_name = $c->param('signatorial') // '';
	if ($peer_name ne '' && $sig ne $peer_name) {
		$c->render(json => { ok => 0, error => 'the body names another machine' });
		return;
	}
	# the peer is awake and telling us so: clear the backoff from when it was not
	&subs::levels_peer_announced($sig);
	# A machine reports only itself. Ignoring a push for our own row stops a
	# stale or spoofed copy replacing the live reading this machine just took.
	if ($sig eq &subs::signatorial_designer()) { $c->render(json => { ok => 1, ignored => 1 }); return; }
	my $snap = &subs::cache_get({ app => '__president', context => 'levels', subcontext => 'current' });
	$snap = { at => &subs::rightNow(), machines => [], devices => [] } unless ref $snap eq 'HASH';
	$snap->{'machines'} = [] unless ref $snap->{'machines'} eq 'ARRAY';
	my @machines = grep { ($_->{'signatorial'} || '') ne $sig } @{ $snap->{'machines'} };
	# The name the house knows a machine by: the OS hostname is often a bare
	# "localhost" on a phone, while the roster's manager URL carries the label
	# (phone.jonathanferwerda.com). Prefer the URL label when the pushed name is
	# generic, exactly as a pull names the row.
	my $hostname = $body->{'hostname'} // '';
	$hostname = substr($hostname, 0, 120);
	unless ($hostname ne '' && $hostname !~ /^(?:localhost|127\.0\.0\.1)$/i) {
		my $rm = &subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0];
		my ($pname) = (($rm ? ($rm->{'manager'} // '') : '') =~ m{^https?://([^/:]+)});
		$pname =~ s/\..*$// if defined $pname && $pname ne '' && $pname !~ /^\d{1,3}(?:\.\d{1,3}){3}$/ && $pname !~ /:/;
		$hostname = $pname if defined $pname && $pname ne '';
	}
	$hostname = 'machine' if $hostname eq '';
	push @machines, {
		signatorial => $sig,
		hostname => $hostname,
		device => $body->{'device'} // '',
		version => $body->{'version'} // '',
		battery => (ref $body->{'battery'} eq 'HASH') ? $body->{'battery'} : {},
		usage => (ref $body->{'usage'} eq 'HASH') ? $body->{'usage'} : undef,
		embedded => (ref $body->{'embedded'} eq 'ARRAY') ? $body->{'embedded'} : [],
		seen => &subs::rightNow(),
	};
	$snap->{'machines'} = \@machines;
	$snap->{'devices'} = &subs::levels_devices(\@machines);
	&subs::cache_set({ app => '__president', context => 'levels', subcontext => 'current', warranty => '-1d' }, $snap);
	$c->render(json => { ok => 1 });
}

# A peer's scheduled wake is its few seconds of availability: it says "my rows
# have moved" and this machine decides whether it needs to pull. The peer's
# newest server_time against the watermark of our last pull from it is a cheap
# answer; the ordinary remote_machine_sync pass then decides precisely and pulls
# through the same path (and counts as that interval's scheduled run).
#
# The same announcement is the moment a priority setting can land: the peer's
# queued items are drained at once, and the fact that it is back is handed on
# over the signed peer rail (once per announcement) so every machine that holds
# a queued item for it can deliver too. `signatorial` names the caller (the
# forwarder on a relayed copy) and `peer` names the machine that woke; a direct
# announcement carries the same value in both.
# POST /manager/available
sub action_45121 {
	my $c = shift;
	unless (&health_allowed($c)) { $c->rendered(403); return; }
	my $body = $c->req->json;
	$body = {} unless ref $body eq 'HASH';
	my $caller = $c->param('signatorial') // '';
	my $sig = $c->param('peer') || $body->{'peer'} || $caller;
	unless ($caller =~ /^[0-9a-f]{32}$/ && $sig =~ /^[0-9a-f]{32}$/) {
		$c->render(json => { ok => 0, error => 'bad signatorial' });
		return;
	}
	# a scheduled wake says "I am here": the backoff its silence earned is over
	&subs::levels_peer_announced($sig);
	my $wm = &subs::db_query('select server_time from backups where reason = ? and signatorial = ? and recipient = ? order by server_time desc limit 1',
		'remote_upgraded', $sig, &subs::signatorial_designer())->hashes->[0] || {};
	my $newest = ($c->param('newest') // $body->{'newest'} // 0) + 0;
	# A write can name the table it moved. The puller caps a phone peer to one
	# table per pass, so remember the hint; sync_plan_step honours it only when
	# that table is genuinely in the plan.
	my $table = $c->param('table') || $body->{'table'} || '';
	$table = '' unless $table =~ /^[a-z_]+$/;
	my $hinted = (length $table && $newest > 0) ? 1 : 0;
	&subs::cache_set({ app => '__president', context => 'sync_priority', subcontext => $sig, warranty => '-5m' }, $table)
		if length $table;
	# A row's own write time can sit below the puller's watermark. Remember that
	# exact cut so the next pull reads the band instead of trusting the table's
	# newest row, and nudge that pass even though `newest > watermark` is false.
	&subs::cache_set({ app => '__president', context => 'sync_row', subcontext => $sig, warranty => '-5m' }, $table . "\t" . $newest)
		if $hinted;
	# Deliver what this machine held for that peer while it was away. A fork so
	# the peer's wake answer is never held behind a slow peer route.
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::remote_relay_queue_run({ only_signatorial => $sig }); };
	}, { name => 'priority relay drain', fork => 1 });
	# Spread the fact that the peer is back, once per announcement per machine.
	# The relay_id is claimed by before_dispatch on arrival; this cache mark is
	# the per-machine "already forwarded" that stops a loop. A copy that names
	# no relay_id (an older build) is not forwarded.
	my $relay_id = $c->param('relay_id') || $body->{'relay_id'} || '';
	if (length $relay_id) {
		my $mark = substr($relay_id, 0, 24);
		my $already = &subs::cache_get({ app => '__president', context => 'available_forward', subcontext => $mark });
		unless ($already) {
			&subs::cache_set({ app => '__president', context => 'available_forward', subcontext => $mark, warranty => '+10m' }, 1);
			my $self = &subs::signatorial_designer() || '';
			&subs::subprocessor(sub {
				Mojo::IOLoop->reset;
				eval { &subs::remote_relay_request($c, {
					override => 'manual',
					url => '/manager/available',
					type => 'post',
					dissemination => 'yes',
					params => {
						signatorial => $self,
						peer => $sig,
						newest => $newest,
						table => $table,
						relay_id => $relay_id,
						source_signatorial => $self,
						relay_from => $self,
					},
				}); };
			}, { name => 'available relay', fork => 1 });
		}
	}
	my $need = ($newest > ($wm->{'server_time'} || 0) || $hinted) ? 1 : 0;
	if ($need) {
		my $now = &subs::rightNow();
		my $pending = &subs::cache_get({ app => '__president', context => 'remote_nudge', subcontext => 'pending' }) || 0;
		&subs::cache_set({ app => '__president', context => 'remote_nudge', subcontext => 'pending', warranty => '-1d' }, $now)
			unless $pending && $now - $pending < 30000;
	}
	$c->render(json => { ok => 1, pull => $need });
}

# POST /manager/relay/hold
#
# A spoke that cannot reach the device its high-sensitivity change names hands
# the item to the hub, which holds it and retries until the device answers. The
# caller is a trusted peer, verified by its pinned signature; the path must be
# one of the curated priority relays, so a peer cannot fill the hub's queue with
# an arbitrary route. The hub's copy is flagged `held`, so it never hands the
# same item on again.
sub action_45122 {
	my $c = shift;
	my $signatorial = $c->param('signatorial') || '';
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		return $c->rendered(403);
	}
	my $raw = $c->param('item') || '';
	my $item = eval { decode_json $raw };
	unless (ref $item eq 'HASH'
		&& ($item->{'path'} // '') =~ m{^/manager/}
		&& $gb::priority_relay_paths{ $item->{'path'} }
		&& ($item->{'remote_uuid'} // '') =~ /^\S{8,}$/
		&& ref $item->{'params'} eq 'HASH') {
		$c->render(json => { ok => 0, error => 'bad item' });
		return;
	}
	my %keep = map { $_ => $item->{$_} } grep { defined $item->{$_} }
		qw(path method params remote_uuid signatorial key server_time extra);
	$keep{'expect_json'} = 1;
	$keep{'priority'} = 1;
	$keep{'held'} = 1;
	$keep{'held_by'} = $signatorial;
	$keep{'held_at'} = &subs::rightNow();
	my $queued = &subs::remote_relay_queue_push(\%keep);
	$c->render(json => { ok => $queued ? 1 : 0, key => ($keep{'key'} // '') });
}

# The house address book. Every machine reports its signed presence here when it
# boots, changes network or wakes; the server merges it and pushes the address
# directory to the other machines. A peer that cannot reach the server relays
# the same signed notice, and a machine whose stored name has gone stale asks
# here rather than waiting out a timeout. All three routes authenticate the
# caller with the signed peer rail (or a loopback caller) inside the handlers.
# POST /manager/address_report
sub action_45146 {
	my $c = shift;
&AddressDirectory::route_report($c);
}

# POST /manager/address_directory
sub action_45147 {
	my $c = shift;
&AddressDirectory::route_directory($c);
}

# GET /manager/address_lookup
sub action_45148 {
	my $c = shift;
&AddressDirectory::route_lookup($c);
}

# GET /manager/health/page
sub action_45150 {
	my $c = shift;
	unless (&health_allowed($c)) { $c->rendered(403); return; }
	my $h = &health_report();
	my $e = sub { &health_html_escape($_[0]) };
	my $db = $h->{'database'};
	my $peers = '';
	foreach my $p ( @{ $h->{'peers'} } ) {
		$peers .= '<tr><td>' . $e->($p->{'hostname'}) . '</td><td>' . $e->($p->{'device'}) . '</td>'
			. '<td>' . $e->($p->{'connection'}) . '</td><td>' . $e->($p->{'version'}) . '</td></tr>';
	}
	$peers = '<tr><td colspan="4" class="dim">no peers linked</td></tr>' unless $peers;
	my $commit = $h->{'commit'} || '-';
	$commit .= ' (dirty)' if $h->{'dirty'};
	my $html = '<!doctype html><html><head><meta charset="utf-8">'
		. '<title>' . $e->($h->{'hostname'}) . ' - jawn health</title>'
		. '<meta http-equiv="refresh" content="5">'
		. '<style>body{font:14px/1.5 system-ui,sans-serif;margin:2rem;color:#222;background:#f7f7f8}'
		. 'h1{font-size:1.15rem}table{border-collapse:collapse;margin:.4rem 0 1.4rem}'
		. 'td,th{border:1px solid #ccc;padding:.2rem .6rem;text-align:left}th{background:#eee}'
		. '.dim{color:#888}.ok{color:#1a7f37;font-weight:600}code{background:#eee;padding:0 .3rem}</style></head><body>'
		. '<h1>' . $e->($h->{'hostname'}) . ' <span class="ok">up</span></h1>'
		. '<table>'
		. '<tr><th>version</th><td>' . $e->($h->{'version'}) . '</td></tr>'
		. '<tr><th>commit</th><td><code>' . $e->($commit) . '</code></td></tr>'
		. '<tr><th>device</th><td>' . $e->($h->{'device'}) . '</td></tr>'
		. '<tr><th>environment</th><td>' . $e->($h->{'environment'}) . '</td></tr>'
		. '<tr><th>schema</th><td>' . $e->($h->{'schema_version'}) . '</td></tr>'
		. '<tr><th>uptime</th><td>' . &health_human_uptime($h->{'uptime'}) . '</td></tr>'
		. '<tr><th>processes</th><td>' . $e->($h->{'processes'}) . '</td></tr>'
		. '<tr><th>database</th><td>' . &health_human_bytes($db->{'bytes'})
			. ' <span class="dim">(wal ' . &health_human_bytes($db->{'wal_bytes'}) . ')</span></td></tr>'
		. '</table>'
		. '<h1>peers</h1><table><tr><th>host</th><th>device</th><th>link</th><th>version</th></tr>' . $peers . '</table>'
		. '<p class="dim">refreshes every 5s</p>'
		. '</body></html>';
	$c->res->headers->content_type('text/html');
	$c->render(data => $html);
}

# POST /manager/setting_setter
sub action_45199 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $subsetting = $c->param('subsetting');
	my $timestamp = $c->param('timestamp');
	# A setting is configuration: the peer ladder puts it at the trusted rung, so
	# a resident peer session that reaches /manager cannot rewrite one.
	unless (&peer_action_gate($c, 'settings')) {
		$c->rendered(403);
		return;
	}
	# The coding nightly pushes to a repo the house names. The panel has its own
	# validated route, but this generic setter is a public door too: validate the
	# value here so a hand-made POST cannot store spaces or credentials and leave
	# the night unable to read its target.
	if ($setting eq 'coding_push_repo' || $setting eq 'coding_app_push_repo') {
		my $which = $setting eq 'coding_app_push_repo' ? 'app' : 'repo';
		my $check = &subs::coding_push_repo_valid($value);
		unless ($check->{'ok'}) {
			$c->render(json => { ok => 0, error => $check->{'error'} });
			return;
		}
		$value = $check->{'value'};
	}
	# A `command` or `kill` is run on an app's appointment and its value is
	# relayed to every open manager tab. The shell forms stay allowed, but a
	# value that looks like script must be one of the validator's browser
	# commands; anything else would run in each tab as the person.
	if (($setting eq 'command' || $setting eq 'kill') && defined $value && length $value) {
		my $jsish = $value =~ /(?:document|window|eval|Function|fetch|alert|console|[<>`]|\$\s*\(|=>|\bfunction\b|;\s*\S)/;
		if ($jsish && !&subs::browser_command_valid($value)) {
			$c->render(json => { ok => 0, error => 'That command runs in every open tab, so only a browser command such as $("#play").trigger("click"); or tree.sound.currentTime = tree.sound.currentTime + 25; is accepted. Save a shell command without script.' });
			return;
		}
	}
	# An address field never accepts a phrase that could spend the wallet. JawnOS
	# stores public addresses only, so a seed phrase or private key is refused
	# here as well as in the panel's own warning.
	if (($setting eq 'wallet_address' || $setting eq 'crypto_asset') && &subs::crypto_looks_like_secret($value)) {
		$c->render(json => { ok => 0, error => 'That looks like a seed phrase or private key. JawnOS only stores a public address.' });
		return;
	}
	if ($setting eq 'wallet_address' && defined $value && length $value) {
		my $asset = $c->param('crypto_asset') || &subs::setting_grabber({ app => $app, setting => 'crypto_asset' });
		unless (&subs::crypto_address_valid($asset, $value)) {
			$c->render(json => { ok => 0, error => 'That does not look like a ' . (uc($asset || 'wallet')) . ' address.' });
			return;
		}
	}
	# An xpub is public, but it is still checked here: a private key, a seed
	# phrase, a key for another coin or a testnet key on a mainnet wallet is
	# refused before it is stored. The preview is the next address it would
	# issue, so the seller can compare it with the device before relying on it.
	my $xpub_note;
	if ($setting eq 'wallet_xpub' && defined $value && length $value) {
		$value =~ s/^\s+|\s+$//g;
		if (&subs::crypto_xpub_is_private($value) || &subs::crypto_looks_like_secret($value)) {
			$c->render(json => { ok => 0, error => 'That is a spending key or a seed phrase. JawnOS stores the public xpub only.' });
			return;
		}
		my $x = &subs::crypto_xpub_decode($value);
		unless ($x) {
			$c->render(json => { ok => 0, error => 'That is not an account xpub (xpub, ypub or zpub).' });
			return;
		}
		my $asset = &subs::setting_grabber({ app => $app, setting => 'crypto_asset' }) || 'BTC';
		unless (uc($asset) eq 'BTC') {
			$c->render(json => { ok => 0, error => 'Per-invoice addresses are Bitcoin only for now.' });
			return;
		}
		my $net = &subs::setting_grabber({ app => $app, setting => 'crypto_network' }) || 'bitcoin';
		if (lc($net) eq 'bitcoin' && $x->{'net'} ne 'main') {
			$c->render(json => { ok => 0, error => 'That is a testnet key; this wallet is on Bitcoin mainnet.' });
			return;
		}
		my $q = &subs::db_query("select max(addr_index) as m from crypto_address where app = ?", $app);
		my $row = $q ? $q->hashes->[0] : undef;
		my $next = (defined $row && defined $row->{'m'}) ? $row->{'m'} + 1 : 0;
		my $preview = &subs::crypto_xpub_address($x, $next);
		$xpub_note = $preview
			? 'Watch-only ready. The next invoice address is ' . $preview->{'address'}
			: 'The key was saved, but the next address could not be derived.';
		if (($x->{'depth'} // 0) != 3) {
			$xpub_note = 'Warning: this key is at depth ' . ($x->{'depth'} // 0) . '; an account xpub is usually depth 3. ' . $xpub_note;
		}
	}
	# the settingSetter() client already carries a device when one is asked for
	# (the Guide's associate saves its Confirm tick with device 'all' so every
	# machine reads the one shared row); the route used to drop it and store the
	# value against this device class instead
	my $device = $c->param('device');
	# The desktop companion's status is a closed set written from its own menu:
	# a hand-made POST must not leave him in a state no surface can name.
	if (($app // '') eq 'health' && ($setting // '') eq 'thejawn_companion_status') {
		$value = (defined $value && ($value eq 'active' || $value eq 'calm' || $value eq 'idle'))
			? $value : 'active';
	}
	# The companion's size is the same closed set, written by its menu: a
	# hand-made POST must not leave a size no surface can name.
	if (($app // '') eq 'health' && ($setting // '') eq 'thejawn_companion_size') {
		$value = (defined $value && ($value eq 'small' || $value eq 'medium' || $value eq 'large'
			|| $value eq 'xl' || $value eq 'gigantic' || $value eq 'humungous'))
			? $value : 'medium';
	}
	if (($app // '') eq 'health' && ($setting // '') eq 'thejawn_companion_surface') {
		$value = (defined $value && ($value eq 'webui' || $value eq 'adaptive'))
			? $value : 'desktop';
	}
	# A secret setting is sealed at rest, the same way the Platform panel
	# seals its provider keys. The hub token is not the house key, but it
	# must not sit in plaintext in the settings table.
	if (($setting // '') eq 'ollama_embed_key' && defined $value && length $value
		&& $value !~ /^JS1:/) {
		$value = &subs::note_encrypter(&subs::suds_grabber(), $value);
	}
	my $old_main_image;
	if ($setting eq 'main_image' && defined $app && length $app) {
		$old_main_image = &subs::setting_grabber({ app => $app, setting => 'main_image' });
	}
	my $s = &subs::setting_setter({ app => $app, setting => $setting, value => $value, timestamp => $timestamp, subsetting => $subsetting, device => $device });
	# A new picture invalidates the renditions of the old one; when the Store is
	# printing pictures, warm the cache for the new one straight away. The paper
	# would make them on its next draw anyway, so a conversion that fails here is
	# only a slower first paper, not a lost setting.
	if ($setting eq 'main_image' && defined $app && length $app) {
		my $old_source = (defined $old_main_image && length $old_main_image)
			? &subs::paper_image_source($old_main_image, $app) : undef;
		&subs::paper_image_forget($old_source)
			if defined $old_source && length $old_source;
		&subs::paper_image_forget($old_main_image)
			if defined $old_main_image && length $old_main_image;
		if (&subs::paper_image_mode() ne 'none' && defined $value && length $value) {
			my $source = &subs::paper_image_source($value, $app);
			&subs::paper_image_cache($source) if defined $source && length $source;
		}
	}
	# A budget's window is taken from s_lock, so a lock toggle changes both the
	# light and the panel. Recompute the app's budget; the runner pushes both.
	if ($setting eq 's_lock' && defined $app && length $app) {
		my $budget = &subs::setting_grabber({ app => $app, setting => 'budget' });
		&budget_runner($app) if defined $budget && $budget =~ /[0-9]/;
		&subs::budget_live_push($app);
	}
	$s->{'note'} = $xpub_note if defined $xpub_note && ref $s eq 'HASH';
	# Turning tracking on writes the first history point at once, so the Measures
	# app has something to chart without waiting for the six-hour tick.
	if ($app eq 'crypto' && $setting eq 'tracking' && defined $value && $value eq 'on') {
		eval { &subs::crypto_tracking_tick({ force => 1, create => 1 }) };
	}
	# Choosing a different history app while tracking is on writes the first
	# point there at once (and gives an app that has no measures its definitions).
	if ($app eq 'crypto' && $setting eq 'tracking_app' && &subs::crypto_tracking_on()) {
		eval { &subs::crypto_tracking_tick({ force => 1, create => 1 }) };
	}
	# a construct change is a person change: keep the people table beside it
	&people_link_sync() if (($setting eq 'pos' || $setting eq 'mab') && defined $app && length $app);
	$c->render(json => $s);
}

# GET /manager/setting_grabber
sub action_45278 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $s = &subs::setting_grabber({ app => $app, setting => $c->param('setting'), subsetting => $c->param('subsetting') });
	$c->render(json => $s);
}

# GET /manager/settings/read
# Any app's setting through the misc_setting cascade (signatorial, then
# device class, then 'all') as JSON - the read the class-only setting_grabber
# route above cannot give, so signatorial writes and house-wide values were
# invisible to a route-level reader. A credential-shaped setting is refused:
# this answers any session, and a token is not a setting to read back.
# Values are capped for the wire; the full value stays in the table.
sub action_1268 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') // '');
	my $setting = $c->param('setting') // '';
	if (!length $app || !length $setting) {
		$c->render(json => { ok => 0, error => 'app and setting are required' });
		return;
	}
	if ($setting =~ /password|passwd|credential|secret|token|pin_hash|api_?key|private_?key/i) {
		$c->render(json => { ok => 0, error => 'that setting is a credential and is not read back' });
		return;
	}
	my $row = eval { &subs::setting_read_cascade({
		app => $app, setting => $setting, device => $c->param('device'),
	}) };
	my $value = $row ? $row->{'value'} : undef;
	my $truncated = 0;
	if (defined $value && length($value) > 8000) {
		$value = substr($value, 0, 8000);
		$truncated = 1;
	}
	$c->render(json => {
		ok => 1, app => $app, setting => $setting,
		value => $value, device => ($row ? $row->{'device'} : undef),
		($truncated ? (truncated => 1) : ()),
	});
}

# POST /manager/setting_deleter
sub action_45284 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $setting = $c->param('setting');
	my $old = &subs::setting_grabber({ app => $app, setting => $setting });
	my $s = &subs::setting_deleter({ app => $app, setting => $setting, device => $c->param('device') });
	if ($setting eq 'main_image' && defined $old && length $old) {
		my $old_source = &subs::paper_image_source($old, $app);
		&subs::paper_image_forget($old_source) if defined $old_source && length $old_source;
		&subs::paper_image_forget($old);
	}
	$c->render(json => $s);
}

# GET /manager/settings_grabber
sub action_45290 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $device = &subs::unformat_name($c->param('device'));
	my $s = &subs::settings::grabber({ app => $app, device => $device });
	$c->render(json => $s);
}

# GET /manager/shell/rooms
# The named rooms the console keeps, newest first, one row per name. A workspace
# panel turns a row into a desk; the console's own recall route restores it.
sub action_45301 {
	my $c = shift;
	my %seen;
	my @rooms;
	my $q = &subs::db_query("select room, timestamp, windows from websockets where app = ? and room is not null order by timestamp desc limit 80", 'tab');
	foreach my $row ( @{ $q->hashes } ) {
		my $name = $row->{'room'} || '';
		next if $name eq '' || $seen{$name}++;
		my $windows = eval { return decode_json($row->{'windows'} || '') } || {};
		my $count = 0;
		foreach my $w ( values %{$windows} ) {
			$count++ if ref $w eq 'HASH' && ($w->{'type'} || '') eq 'window';
		}
		push @rooms, { name => $name, timestamp => 0 + ($row->{'timestamp'} || 0), windows => $count };
	}
	$c->render(json => { ok => 1, rooms => \@rooms });
}

# GET /manager/shell/machines
# The peers a workspace can stand for, as the Go button knows them.
sub action_45302 {
	my $c = shift;
	my %seen;
	my @machines;
	foreach my $rm ( @{ &subs::remote_machine_lister({ self => 'no', mirrors => 'none' }) } ) {
		next unless ref $rm eq 'HASH';
		my $uuid = $rm->{'uuid'} || '';
		my $manager = $rm->{'manager'} || '';
		next if $uuid eq '' && $manager eq '';
		my $name = $rm->{'hostname'} || $rm->{'device'} || $uuid || $manager;
		my $key = $uuid || $manager;
		next if $seen{$key}++;
		push @machines, {
			uuid => $uuid,
			manager => $manager,
			hostname => $name,
			device => $rm->{'device'} || '',
			status => $rm->{'status'} || '',
			connection => $rm->{'connection'} || '',
			signatorial => ($rm->{'signatorial'} || ''),
			# Online when the peer's own row says it is connected, or when the
			# lister found it reachable on our LAN (`lan => 'yes'`): a same-wifi
			# peer can answer here before its connection/status fields settle.
			online => ((($rm->{'connection'} || '') eq 'active'
				|| ($rm->{'status'} || '') eq 'connected'
				|| ($rm->{'lan'} || '') eq 'yes') ? 1 : 0),
		};
	}
	@machines = sort { lc($a->{'hostname'}) cmp lc($b->{'hostname'}) } @machines;
	$c->render(json => { ok => 1, machines => \@machines });
}

# GET /manager/shell/workspace_house
# The house's desks and their per-desk window rosters. Each desk is its own
# house-wide settings row (`workspace_desk_<id>`), assembled and sorted by the
# domain helper, so a desk written on one machine never clobbers another desk
# written elsewhere. A desk's host names the peer that owns it, so a workspace
# can be shown even when this machine did not build it.
sub action_45303 {
	my $c = shift;
	$c->render(json => { ok => 1, house => &subs::workspace_house_read() });
}

# Keep only the desk fields the console restores. Unknown keys are dropped; a
# string is clipped to its limit; an enumerated value falls to its default; a
# bar or window that is not an object, and a window with no app, is dropped.
sub _workspace_desk_clean {
	my $desk = shift;
	my $clip = sub {
		my ($v, $limit) = @_;
		return undef if !defined $v || ref $v;
		$v = "$v";
		$v = substr($v, 0, $limit) if length($v) > $limit;
		return $v;
	};
	my $number = sub {
		my $v = shift;
		return (defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?$/) ? 0 + $v : undef;
	};

	my %clean;
	$clean{'id'} = $clip->($desk->{'id'}, 80);
	foreach my $field ( qw/name host host_name/ ) {
		my $v = $clip->($desk->{$field}, 80);
		$clean{$field} = $v if defined $v;
	}
	my $kind = $clip->($desk->{'kind'}, 80);
	$clean{'kind'} = (defined $kind && $kind =~ /^(?:local|room|peer)$/) ? $kind : 'local';
	my $order = $number->($desk->{'order'});
	$order = 0 unless defined $order;
	$order = 0 if $order < 0;
	$order = 1000 if $order > 1000;
	$clean{'order'} = int($order);
	my $updated = $number->($desk->{'updated'});
	$clean{'updated'} = defined $updated ? int($updated) : 0;

	if (ref $desk->{'bars'} eq 'ARRAY') {
		my @bars;
		foreach my $bar ( @{ $desk->{'bars'} } ) {
			last if @bars >= 20;
			next unless ref $bar eq 'HASH';
			my %keep;
			my $id = $clip->($bar->{'id'}, 80);
			$keep{'id'} = $id if defined $id;
			my $bkind = $clip->($bar->{'kind'}, 80);
			$keep{'kind'} = $bkind if defined $bkind && $bkind =~ /^(?:taskbar|dock)$/;
			my $mode = $clip->($bar->{'mode'}, 80);
			$keep{'mode'} = $mode if defined $mode && $mode =~ /^(?:edge|floating)$/;
			my $edge = $clip->($bar->{'edge'}, 80);
			$keep{'edge'} = $edge if defined $edge && $edge =~ /^(?:bottom|top|left|right|hidden)$/;
			my $align = $clip->($bar->{'align'}, 80);
			$keep{'align'} = $align if defined $align && $align =~ /^(?:left|center|right)$/;
			$keep{'primary'} = $bar->{'primary'} ? 1 : 0;
			foreach my $axis ( qw/x y w h/ ) {
				my $n = $number->($bar->{$axis});
				$keep{$axis} = $n if defined $n;
			}
			push @bars, \%keep;
		}
		$clean{'bars'} = \@bars;
	}
	# The primary taskbar and dock belong to the machine that hosts the desk. A
	# client that pushes an adopted desk can arrive without the flag; naming the
	# host's own primary pair here keeps the main bars the person laid out, for
	# every writer, rather than trusting a client copy that says primary 0.
	my $local_sig = &subs::signatorial_designer();
	if (defined $clean{'host'} && length $clean{'host'} && $clean{'host'} eq $local_sig && ref $clean{'bars'} eq 'ARRAY') {
		for my $bar ( @{ $clean{'bars'} } ) {
			next unless ref $bar eq 'HASH';
			my $id = $bar->{'id'} // '';
			$bar->{'primary'} = 1 if $id eq 'bar-taskbar-main' || $id eq 'bar-dock-main';
		}
	}

	if (ref $desk->{'windows'} eq 'ARRAY') {
		my @windows;
		foreach my $w ( @{ $desk->{'windows'} } ) {
			last if @windows >= 100;
			next unless ref $w eq 'HASH';
			my $app = $clip->($w->{'app'}, 80);
			next unless defined $app && length $app;
			my %keep = ( app => $app );
			foreach my $field ( qw/key terminal_id window_id title visible size/ ) {
				my $v = $clip->($w->{$field}, 200);
				$keep{$field} = $v if defined $v;
			}
			push @windows, \%keep;
		}
		$clean{'windows'} = \@windows;
	}

	foreach my $field ( qw/room peer/ ) {
		my $map = $desk->{$field};
		next unless ref $map eq 'HASH';
		my %keep;
		foreach my $key ( sort keys %{$map} ) {
			last if keys(%keep) >= 20;
			next if length($key) > 40;
			my $v = $clip->($map->{$key}, 200);
			next unless defined $v;
			$keep{"$key"} = $v;
		}
		$clean{$field} = \%keep;
	}

	return \%clean;
}

# POST /manager/shell/workspace_desk
# Add, replace or remove one desk in the house roster. Each desk lives in its own
# house-wide settings row (`workspace_desk_<id>`), so the per-row newest-wins
# peer merge keeps every desk independently: a desk written here no longer
# rewrites the whole roster and clobbers a different desk written elsewhere. The
# desk is clipped to the fields the console restores, stamped with the writer's
# signatorial, and a removal leaves a tombstone row so the removal syncs too.
sub action_45304 {
	my $c = shift;

	my $desk = eval { decode_json($c->param('desk') // '') };
	unless (ref $desk eq 'HASH') {
		$c->render(json => { ok => 0, error => 'A desk must be a JSON object.' }, status => 400);
		return;
	}
	my $id = $desk->{'id'};
	unless (defined $id && !ref $id && length($id) && length($id) <= 80) {
		$c->render(json => { ok => 0, error => 'A desk needs an id of at most 80 characters.' }, status => 400);
		return;
	}
	my $setting = 'workspace_desk_' . $id;

	my $stored = eval { decode_json(&subs::setting_grabber({ app => 'misc', setting => $setting, device => 'all' }) // '') };
	$stored = undef unless ref $stored eq 'HASH';

	# Takeover compare-and-set: a caller that expected a particular host is
	# refused when another machine claimed the desk first.
	if (defined $c->param('expected_host')) {
		my $expected = $c->param('expected_host') // '';
		if ($stored && defined $stored->{'host'} && $stored->{'host'} ne $expected) {
			$c->render(json => { ok => 0, conflict => 1, host => $stored->{'host'} });
			return;
		}
	}

	my $signatorial = $c->param('signatorial');
	$signatorial = '' unless defined $signatorial;

	if ($c->param('remove')) {
		my $stored_host = $stored ? $stored->{'host'} : undef;
		unless (!$stored || !defined $stored_host || $stored_host eq '' || $stored_host eq $signatorial) {
			$c->render(json => { ok => 0, error => 'not the host' });
			return;
		}
		my $tombstone = {
			id => $id,
			removed => 1,
			updated => 0 + &subs::rightNow(),
			host => $signatorial,
		};
		&subs::setting_setter({ app => 'misc', setting => $setting, device => 'all', value => encode_json($tombstone) });
		$c->render(json => { ok => 1, updated => $tombstone->{'updated'} });
		return;
	}

	# A tombstone is final. A stale or offline client re-posting a normal desk
	# must not resurrect one that another machine removed; a return uses a new id.
	if ($stored && $stored->{'removed'}) {
		$c->render(json => { ok => 0, error => 'removed' });
		return;
	}

	my $clean = _workspace_desk_clean($desk);
	# A desk write that does not carry `windows` keeps the stored legacy host
	# roster rather than erasing it. A posted `windows` key (even an empty array)
	# still replaces it.
	if (!exists $desk->{'windows'} && $stored && ref $stored->{'windows'} eq 'ARRAY') {
		$clean->{'windows'} = $stored->{'windows'};
	}
	$clean->{'id'} = $id;
	$clean->{'version'} = 1;
	$clean->{'updated'} = 0 + &subs::rightNow();

	my $house = &subs::workspace_house_read();
	my @current = @{ $house->{'workspaces'} || [] };
	my $known = grep { ($_->{'id'} // '') eq $id } @current;
	if (!$known && @current >= 40) {
		$c->render(json => { ok => 0, error => 'too many desks' });
		return;
	}

	&subs::setting_setter({ app => 'misc', setting => $setting, device => 'all', value => encode_json($clean) });
	$c->render(json => { ok => 1, updated => $clean->{'updated'} });
}

# POST /manager/shell/workspace_roster
# One machine's window roster for one desk. Every machine writes its own
# house-wide row (`workspace_roster_<desk>_<signatorial>`), so the switcher can
# pool every machine's windows without one machine clobbering another. The
# roster is clipped to the fields the switcher shows; an entry without an app is
# dropped, and an empty roster is kept (the client hides an empty pool).
sub action_45305 {
	my $c = shift;

	my $desk = $c->param('desk');
	unless (defined $desk && !ref $desk && length($desk) && length($desk) <= 80) {
		$c->render(json => { ok => 0, error => 'A desk needs an id of 1 to 80 characters.' }, status => 400);
		return;
	}
	my $signatorial = $c->param('signatorial');
	unless (defined $signatorial && !ref $signatorial && length($signatorial) && length($signatorial) <= 80) {
		$c->render(json => { ok => 0, error => 'A roster needs a signatorial of 1 to 80 characters.' }, status => 400);
		return;
	}
	# A forget is a tombstone, not a delete: the row stays so the removal syncs
	# to every machine, and it needs no windows.
	my $remove = $c->param('remove');
	my $removed = (defined $remove && !ref $remove && $remove) ? 1 : 0;
	my $relayed = (($c->param('relayed') || '') eq 'yes'
		|| ($c->param('dissemination') || '') eq 'yes'
		|| ($c->param('relay_id') || '') ne '') ? 1 : 0;
	if ($relayed) {
		my $peer_sig = $c->param('source_signatorial') || $c->param('signatorial') || '';
		my $peer_rm = $peer_sig ? &subs::db_select('remote_machines', undef, { signatorial => $peer_sig })->hash : undef;
		unless (($peer_rm && $peer_rm->{'pubkey'} && &subs::peer_verify($c, $peer_rm)) || &app_peer_ok($c)) {
			$c->render(json => { ok => 0, error => 'peer signature required' }, status => 403);
			return;
		}
	}

	my $clip = sub {
		my ($v, $limit) = @_;
		return undef if !defined $v || ref $v;
		$v = "$v";
		$v = substr($v, 0, $limit) if length($v) > $limit;
		return $v;
	};

	my @clean;
	unless ($removed) {
		my $windows = eval { decode_json($c->param('windows') // '') };
		unless (ref $windows eq 'ARRAY') {
			$c->render(json => { ok => 0, error => 'Windows must be a JSON array.' }, status => 400);
			return;
		}
		foreach my $w ( @{$windows} ) {
			last if @clean >= 100;
			next unless ref $w eq 'HASH';
			my $app = $clip->($w->{'app'}, 80);
			next unless defined $app && length $app;
			my %keep = ( app => $app );
			foreach my $field ( qw/key terminal_id window_id title icon visible size section share share_url activity/ ) {
				my $limit = ($field eq 'share' || $field eq 'share_url') ? 500 : 80;
				my $v = $clip->($w->{$field}, $limit);
				$keep{$field} = $v if defined $v;
			}
			push @clean, \%keep;
		}
	}

	my $host_name = $clip->($c->param('host_name'), 80);
	$host_name = '' unless defined $host_name;

	my $setting = 'workspace_roster_' . $desk . '_' . $signatorial;
	my $value = {
		desk        => "$desk",
		signatorial => "$signatorial",
		host_name   => $host_name,
		windows     => \@clean,
		updated     => 0 + &subs::rightNow(),
	};
	if ($removed) {
		# A forget keeps the row as a tombstone so the removal syncs: it carries
		# the identity and the stamp, never any windows.
		$value = {
			desk        => "$desk",
			signatorial => "$signatorial",
			host_name   => $host_name,
			removed     => 1,
			updated     => 0 + &subs::rightNow(),
		};
	}
	&subs::setting_setter({ app => 'misc', setting => $setting, device => 'all', value => encode_json($value) });
	$c->render(json => { ok => 1, updated => $value->{'updated'} });
	# Tell every connected page at once, after the response is set so a slow push
	# cannot hold the write. The sender walks both $gb::ws and $gb::remote_ws; the
	# frame is already capped (100 windows), and a remove is an empty one.
	eval {
		&Websocket::send('server', {
			type        => 'workspace_roster',
			desk        => "$desk",
			signatorial => "$signatorial",
			name        => $host_name,
			windows     => $removed ? [] : \@clean,
			removed     => $removed,
		});
	};
	if ($relayed) {
		# A machine just told the house where its screens are; wake the claim
		# board watcher now on the machine that holds the checkout.
		eval { &subs::subprocessor(sub {
			eval { &subs::intelligence_claim_watch_tick() };
		}, { name => 'claim board roster nudge', fork => 1 }); };
	}
	# Hand the roster to the other machines now, so a machine watching which
	# sub-screens are open sees the change without waiting for the house sync.
	if (!$relayed) {
		my $self = &subs::signatorial_designer() || '';
		my $relay_id = &subs::random_string_creator(30);
		eval { &subs::relay_fresh($relay_id) };
		my %relay = (
			desk => "$desk",
			signatorial => "$signatorial",
			host_name => $host_name,
			windows => encode_json($removed ? [] : \@clean),
			remove => ($removed ? 1 : 0),
			dissemination => 'yes',
			source_signatorial => $self,
			relay_from => $self,
			relay_id => $relay_id,
		);
		eval { &subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&subs::remote_relay_request($c, {
				override => 'manual',
				url => '/manager/shell/workspace_roster',
				type => 'post',
				dissemination => 'yes',
				params => \%relay,
			});
		}, { name => 'workspace roster relay', fork => 1 }); };
	}
}

# GET /manager/shell/workspace_status
# The switcher's one health read: desks with their hosts and window counts,
# every machine's usage/battery/seen state, this machine's own row, and the
# saved rooms. The fast stamp is set here, not in the helper, so only an open
# panel asks the levels loop for a fresh pass; the existing machines, rooms and
# workspace_house routes stay as they were for older pages.
sub action_45306 {
	my $c = shift;
	&subs::levels_fast_request();
	$c->render(json => { ok => 1, %{ &subs::workspace_status_read() } });
}

# GET /manager/marker/appointments
# The records Save to appointment can offer: the most recent appointments that
# are not Marker drawings themselves, so a drawing attached to one is read
# where that record is read. The client formats the timestamp.
sub action_44905 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') || 'marker');
	my $q = &subs::db_query("select uuid, app, timestamp from appointments where uuid is not null and uuid != '' and app != ? order by timestamp desc limit 40", $app);
	my @appointments;
	foreach my $row ( @{$q->hashes} ) {
		next unless $row->{'uuid'} && length $row->{'uuid'};
		push @appointments, {
			uuid => $row->{'uuid'},
			app => &subs::unformat_name($row->{'app'}),
			name => &subs::format_name($row->{'app'}),
			timestamp => $row->{'timestamp'}
		};
	}
	$c->render(json => { appointments => \@appointments });
}

1;
