package Manager;

# manager_travel: route actions moved out of Manager.pl, one sub per route so a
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
use File::Path;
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

# POST /manager/travel/delete_map
sub action_15354 {
	my $c = shift;
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $app = $c->param('app');
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	# a guessed map has no appointment to detach from (the atlas draws it from the
	# travel folder): drop the record and the picture with it
	my ($guess) = grep { $_->{'uuid'} eq $file_uuid && $_->{'guessed'} } @{$maps};
	if ($guess) {
		@{$maps} = grep { $_->{'uuid'} ne $file_uuid } @{$maps};
		&subs::setting_setter({ app => 'travel', setting => 'maps', value => encode_json $maps });
		unlink $guess->{'f'} if $guess->{'f'} && $guess->{'f'} =~ m{/guess_[^/]+\.png(\.enc)?$};
		$c->render(json => { uuid => $file_uuid, deleted => 'yes' });
		return;
	}
	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];

	foreach my $file ( @{$files} ) {
		if ($file->{'uuid'} eq $file_uuid) {
			delete $file->{'function'};
			delete $file->{'scale'};
			delete $file->{'home_plate'};
		}
	}
	@{$maps} = grep { $_->{'uuid'} ne $file_uuid } @{$maps};
	my $jfiles = encode_json $files;
	my $jmaps = encode_json $maps;

	&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
	&subs::db_update('appointments', { file => $jfiles, server_time => &subs::rightNow() }, { uuid => $appt->{'uuid'}, app => $app });


	$c->render(json => $maps);
}

# GET /manager/travel
sub action_32638 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $contents = &travel_grabber($c);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'travel', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# The pictures and videos taken while the house was at a place. A file carries no
# coordinates of its own, so the media is joined to the position fixes the house
# kept: a photo belongs to a place if a fix inside the area was recorded around the
# time it was taken. The area is the ground the map is showing when the caller
# names it, else a small circle around the point. That is the honest reading of
# "taken near here" for a library whose photos have no GPS of their own.
# GET /manager/travel/nearby
sub action_32651 {
	my $c = shift;
	my $lat = 0 + ($c->param('lat') || 0);
	my $lon = 0 + ($c->param('lon') || 0);
	return $c->render(json => { items => [] }) unless $lat || $lon;
	my $items = &travel_nearby_items(
		lat => $lat,
		lon => $lon,
		radius => $c->param('radius'),
		window => $c->param('window'),
		limit => $c->param('limit'),
		nw_lat => $c->param('nw_lat'),
		nw_lon => $c->param('nw_lon'),
		se_lat => $c->param('se_lat'),
		se_lon => $c->param('se_lon')
	);
	$c->render(json => { items => $items });
}

# A plate set from the map: it joins the app's own home_plate_duties with its own
# coordinates, so one app can have several plates (a franchise at each shop) and
# every plate triggers its own app.
# POST /manager/travel/plate
sub action_32878 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') || '');
	my $lat = 0 + ($c->param('latitude') || 0);
	my $lon = 0 + ($c->param('longitude') || 0);
	my $metres = 0 + ($c->param('radius') || 200);
	my $placement = ($c->param('placement') || '') eq 'outside' ? 'outside' : 'within';
	my $action = $c->param('action') || 'start';
	my %allowed = map { $_ => 1 } qw(none start record stop command kill);
	$action = 'start' unless $allowed{$action};
	return $c->render(json => { error => 'an app is needed' }) unless length $app;
	# A duty that names no ground uses the app's own home plate, so a spoken
	# rule ("stop the music when I leave") needs only the app and the action.
	if (!$lat && !$lon) {
		my $base = eval { decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate' }) } || {};
		$lat = 0 + ($base->{latitude} || 0);
		$lon = 0 + ($base->{longitude} || 0);
	}
	return $c->render(json => { error => 'that place is not valid' }) unless $lat || $lon;
	return $c->render(json => { error => 'that app is hidden' }) if &subs::app_hidden_now($app);
	$metres = 10 if $metres < 10;
	$metres = 5000 if $metres > 5000;
	my $duties = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate_duties' }) } || [];
	my $plate = {
		uuid => &subs::random_string_creator(22),
		timestamp => &subs::rightNow(),
		placement => $placement,
		distance => sprintf('%.3f', $metres / 1000),
		action => $action,
		self => 'on',
		app => $app,
		device => '',
		latitude => sprintf('%.7f', $lat),
		longitude => sprintf('%.7f', $lon),
	};
	push @{$duties}, $plate;
	&subs::setting_setter({ app => $app, setting => 'home_plate_duties', value => encode_json $duties });
	# the app needs a base plate for the older readers; the first one set here is it
	my $base = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate' }) } || {};
	if (!$base->{'latitude'}) {
		$base = {
			app => $app, type => 'home_plate', uuid => &subs::random_string_creator(22),
			timestamp => &subs::rightNow(), server_time => &subs::rightNow(),
			latitude => $plate->{'latitude'}, longitude => $plate->{'longitude'}
		};
		&subs::setting_setter({ app => $app, setting => 'home_plate', value => encode_json $base });
	}
	$c->render(json => { saved => 1, app => $app, name => &subs::format_name($app), plate => $plate });
}

# GET /manager/travel/continent
sub action_33472 {
	my $c = shift;
	my $settings = &subs::settings_grabber({ app => 'travel' });
	# guesses ride along only while the guess toggle is on, here as in the viewer
	my $maps = &travel_atlas_maps(eval { return decode_json $settings->{'maps'} } || [], ($settings->{'guess_enabled'} eq 'enabled'));
	my $points = &travel_atlas_points($c->param('start'), $c->param('end'));
	my $appointments = &travel_atlas_appointments($c->param('start'), $c->param('end'));
	my $home_plates = &travel_atlas_home_plates();
	my $here = &travel_here_position();
	# the maps switched off in the Travel picker stay off on the background too
	my $hidden_maps = eval { return decode_json $settings->{'hidden_maps'} } || [];
	my %hidden = map { $_ => 1 } @{$hidden_maps};
	$maps = [ grep { $_->{'guessed'} || !$hidden{ $_->{'uuid'} } } @{$maps} ];
	my %map_keys = map { $_ => &subs::secret_setting_read('__president', 'map_key_' . $_) } qw(maptiler mapbox stadia thunderforest carto);
	$c->render(json => {
		maps => $maps,
		points => $points,
		appointments => $appointments,
		home_plates => $home_plates,
		here => $here,
		provider => $settings->{'map_provider'} || 'none',
		custom_url => $settings->{'map_custom_url'} || '',
		keys => \%map_keys
	});
}

# Guess the empty ground in what the client is looking at: the largest pocket of
# unmapped ground in the view, grown 40% into the blanks around it (never across a
# measured map - the guess may only ever show where nothing is known), drawn by
# the Plat Image-generation model from a conservative description of what all the
# maps around it show (the Vision model reads each one's own part of that ground
# first). The picture is filed sealed under the photo location's `me` folder - the
# place the mugshot lives - and the record is kept beside the measured maps,
# georeferenced to exactly that ground, dashed and named 'guess: ...' so it never
# passes for a measured map. It is drawn under every measured map and counts as
# ground already known, so a gap is generated once and never again. A guess
# covering the same ground is replaced, picture and all.
# POST /manager/travel/guess_gap
sub action_33508 {
	my $c = shift;
	my $view = {
		minLat => 0 + ($c->param('minLat') || 0),
		maxLat => 0 + ($c->param('maxLat') || 0),
		minLon => 0 + ($c->param('minLon') || 0),
		maxLon => 0 + ($c->param('maxLon') || 0),
	};
	unless ($view->{'maxLat'} > $view->{'minLat'} && $view->{'maxLon'} > $view->{'minLon'}) {
		$c->render(json => { error => 'no view of the ground was given' });
		return;
	}
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my @placed;
	foreach my $map ( @{$maps} ) {
		&travel_map_home_plate($map);
		my $bounds = &travel_map_bounds($map);
		next unless $bounds;
		push @placed, { uuid => $map->{'uuid'}, name => ($map->{'name'} || $map->{'uuid'}), map => $map, bounds => $bounds };
	}
	unless (@placed) { $c->render(json => { error => 'no placed maps yet to read the ground from' }); return; }

	# only the ground nobody has mapped: the largest empty pocket in the view,
	# grown through the blanks around it and widened towards the canvas's own
	# shape, stopping at every map it meets
	my $pocket = &travel_uncovered_pocket(\@placed, $view);
	unless ($pocket) { $c->render(json => { covered => 'yes', note => 'everything in this view is already covered' }); return; }
	$pocket = &travel_pocket_widen(&travel_pocket_grow($pocket, 0.4), $view);
	my $box = &travel_grid_box($view, $pocket);

	my $pi = 3.14159265358979;
	my $mpd = 6372800 * $pi / 180;
	my $mid_lat = ($box->{'minLat'} + $box->{'maxLat'}) / 2;
	my $mid_lon = ($box->{'minLon'} + $box->{'maxLon'}) / 2;
	my $mpd_lon = $mpd * cos($mid_lat * $pi / 180);
	my $lon_metres = ($box->{'maxLon'} - $box->{'minLon'}) * $mpd_lon;
	my $lat_metres = ($box->{'maxLat'} - $box->{'minLat'}) * $mpd;
	# never longer than 30 km, so a huge blank is filled in sane pieces
	my $longest = $lon_metres > $lat_metres ? $lon_metres : $lat_metres;
	if ($longest > 30000) {
		my $shrink = 30000 / $longest;
		my $half_lat = ($lat_metres * $shrink) / 2 / $mpd;
		my $half_lon = ($lon_metres * $shrink) / 2 / $mpd_lon;
		$box->{'minLat'} = $mid_lat - $half_lat; $box->{'maxLat'} = $mid_lat + $half_lat;
		$box->{'minLon'} = $mid_lon - $half_lon; $box->{'maxLon'} = $mid_lon + $half_lon;
		$lat_metres *= $shrink;
		$lon_metres *= $shrink;
	}

	# what the maps around the pocket show of it, read conservatively
	my ($described) = &travel_guess_describe_area($c, \@placed, $box);
	my @names = &travel_box_names(\@placed, $box, 2);
	my $name = 'guess';
	$name .= ' near ' . $names[0] if scalar @names == 1;
	$name .= ' between ' . $names[0] . ' and ' . $names[1] if scalar @names >= 2;
	$name .= ' ' . sprintf('%.3f,%.3f', $mid_lat, $mid_lon) unless scalar @names;

	my $prompt = 'A seamless top-down aerial satellite photograph filling one unmapped patch of ground' . (@names ? ' among maps of ' . join(' and ', @names) : '') . '.';
	$prompt .= ' ' . $described if $described && $described =~ /\S/;
	$prompt .= ' Conservative continuation of the surrounding land: roads and rivers run straight on unless the neighbouring maps show otherwise; no invented bends, junctions, towns or landmarks; the same season and imagery style as the neighbouring maps. No borders, no labels, no text, no icons, no arrows.';

	# the canvas: the long side 1024, the short side proportional but never under
	# 256 (the image model refuses less), rounded to the 64s the model likes. The
	# pocket's short axis has already been widened towards this shape, over empty
	# ground only; whatever it could not reach just stretches the picture a little -
	# the ground box itself is never grown over a map
	my ($px_lon, $px_lat);
	if ($lon_metres >= $lat_metres) {
		$px_lon = 1024;
		$px_lat = int(((1024 * $lat_metres / $lon_metres) / 64) + 0.5) * 64;
		$px_lat = 256 if $px_lat < 256;
		$px_lat = 1024 if $px_lat > 1024;
	}
	else {
		$px_lat = 1024;
		$px_lon = int(((1024 * $lon_metres / $lat_metres) / 64) + 0.5) * 64;
		$px_lon = 256 if $px_lon < 256;
		$px_lon = 1024 if $px_lon > 1024;
	}

	my ($bytes, $mime, $err) = &subs::ai_text_to_image({
		prompt => $prompt,
		negative_prompt => 'text, labels, letters, watermark, border, frame, user interface, legend, invented landmarks, fantasy, horizon, perspective view, close-up',
		width => $px_lon,
		height => $px_lat
	});
	unless ($bytes) { $c->render(json => { error => $err || 'the image model returned nothing' }); return; }

	# where it is filed: sealed, under the photo location's `me` folder - the same
	# place the mugshot lives. A guess is a picture the app keeps (so the same gap
	# is never generated twice), not an appointment's file, so it sits with the
	# pictures the device holds for itself
	my $photo = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $device }) || 'Pictures';
	my $folder = &subs::home($photo) . '/me';
	eval { File::Path::make_path($folder) };
	my $guess_uuid = &subs::random_string_creator(15);
	my $raw = $folder . '/guess_' . $guess_uuid . '.png';
	write_file($raw, $bytes);

	my ($w, $h) = (0, 0);
	my $identified = &subs::image_bridge_identify($raw);
	if ($identified) { ($w, $h) = ($identified->{'width'}, $identified->{'height'}); }
	else {
		open(my $identify, '-|', 'magick', 'identify', '-format', '%w %h', $raw);
		if ($identify) { my $line = <$identify>; close $identify; ($w, $h) = split ' ', ($line || ''); }
	}
	($w, $h) = ($px_lon, $px_lat) unless $w && $h;

	my $secret = &subs::suds_grabber();
	my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
	my $file_path = $folder . '/guess_' . $guess_uuid . '.png.enc';
	&subs::openssl_file_crypt('e', $standard, $secret, $raw, $file_path, 0, 1);
	unless (-e $file_path && -s $file_path) {
		unlink $raw;
		$c->render(json => { error => 'the guess could not be sealed' });
		return;
	}
	system('shred', '-u', $raw);

	my $centre_lat = ($box->{'minLat'} + $box->{'maxLat'}) / 2;
	my $centre_lon = ($box->{'minLon'} + $box->{'maxLon'}) / 2;
	my $bar_metres = int(($lon_metres / 4) + 0.5);
	$bar_metres = 1 if $bar_metres < 1;
	my $entry = {
		uuid => $guess_uuid,
		app => 'travel',
		type => 'image',
		function => 'map',
		name => $name,
		'f' => $file_path,
		guessed => 1,
		guess_area => $box,
		guess_names => \@names,
		guess_prompt => $prompt,
		guessed_by => &subs::setting_grabber({ app => 'mail', setting => 'text_to_image_assistant' }),
		server_time => &subs::rightNow(),
		home_plate => {
			x => $w / 2, y => $h / 2, width => $w, height => $h,
			latitude => $centre_lat, longitude => $centre_lon,
			legend => 'guessed', formatted_legend => 'guessed'
		},
		scale => {
			first => { x => $w * 0.1, y => $h - 12 },
			last => { x => ($w * 0.1) + ($w / 4), y => $h - 12 },
			width => $w, height => $h,
			legend => $bar_metres, formatted_legend => $bar_metres . ' m'
		},
		rotate => 0
	};
	# a guess covering the same ground is a re-roll: it replaces the old one,
	# picture and all; guesses beside it are kept
	my @replace;
	foreach my $old ( @{$maps} ) {
		next unless $old->{'guessed'};
		my $ob = &travel_map_bounds($old);
		next unless $ob;
		my $old_lat = ($ob->{'nw'}->{'lat'} + $ob->{'se'}->{'lat'}) / 2;
		my $old_lon = ($ob->{'nw'}->{'lon'} + $ob->{'se'}->{'lon'}) / 2;
		my $old_covers = ($centre_lat <= $ob->{'nw'}->{'lat'} && $centre_lat >= $ob->{'se'}->{'lat'} && $centre_lon >= $ob->{'nw'}->{'lon'} && $centre_lon <= $ob->{'se'}->{'lon'});
		my $new_covers = ($old_lat <= $box->{'maxLat'} && $old_lat >= $box->{'minLat'} && $old_lon >= $box->{'minLon'} && $old_lon <= $box->{'maxLon'});
		next unless $old_covers || $new_covers;
		unlink $old->{'f'} if $old->{'f'} && $old->{'f'} =~ m{/guess_[^/]+\.png(\.enc)?$};
		push @replace, $old->{'uuid'};
	}
	@{$maps} = grep { my $u = $_->{'uuid'}; !grep { $_ eq $u } @replace } @{$maps};
	push @{$maps}, $entry;
	&subs::setting_setter({ app => 'travel', setting => 'maps', value => encode_json $maps });
	$c->render(json => { uuid => $guess_uuid, name => $entry->{'name'}, prompt => $prompt, width => $w, height => $h, names => \@names });
}

# The picture behind a guessed map (session-guarded, like every manager route).
# The picture is sealed under the photo location's `me` folder, like the mugshot,
# so it is opened here the way /mugshot opens one.
# GET /manager/travel/guess_image
sub action_33680 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my ($map) = grep { $_->{'uuid'} eq $uuid && $_->{'guessed'} } @{$maps};
	unless ($map && $map->{'f'} && -e $map->{'f'}) { $c->rendered(404); return; }
	my $data;
	if ($map->{'f'} =~ /\.enc$/) {
		my $secret = &subs::suds_grabber();
		my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
		# A map picture sealed before a rotation is under the retired key, whose
		# oldkey row note_legacy_candidates keeps; try the current key and then it.
		my @secrets = ($secret);
		push @secrets, @{ &subs::note_legacy_candidates($secret) };
		my $opened = &subs::sealed_file_open($map->{'f'}, \@secrets, [ $standard ], 0,
			sub { return &subs::plaintext_verdict($_[0]); });
		$data = $opened ? $opened->{'data'} : undef;
	}
	else {
		$data = eval { read_file($map->{'f'}) };
	}
	unless (defined $data && length $data) { $c->rendered(404); return; }
	$c->res->headers->content_type('image/png');
	$c->res->headers->cache_control('private, max-age=60');
	$c->render(data => $data);
}

# GET /manager/travel/viewer
sub action_33700 {
	my $c = shift;
	if ($c->param('settings')) {
		my $set = eval { return decode_json $c->param('settings') } || {};
		foreach my $s ( keys %{$set} ) {
			if ( $set->{$s} ) {
				&subs::setting_setter({ app => 'travel', setting => $s, value => $set->{$s} });
			}
			else {
				&subs::setting_deleter({ app => 'travel', setting => $s });
			}
		}
	}

	my $settings = &subs::settings_grabber({ app => 'travel' });
	my $timestamp = $c->param('timestamp');
	$timestamp = &subs::rightNow() unless defined $timestamp && $timestamp =~ /^\d+$/;
	my $uuid = $c->param('uuid');
	my $time_scope = $c->param('time_scope') ? $c->param('time_scope') : '5minute';
	# The Start and End fields are ages ("an hour ago"), not moments: the window
	# keeps its span however long Travel is left unopened. A pair written before
	# the ages were kept is a fixed moment with no age beside it, and a fixed
	# moment only grows more wrong with every day; drop it once so the view opens
	# on Now rather than on the week the stale pair stretched to.
	if ( &subs::travel_window_legacy($settings) ) {
		&subs::setting_deleter({ app => 'travel', setting => $_ }) for qw(start_time end_time);
		delete @{$settings}{qw(start_time end_time)};
	}
	my $window = &subs::travel_window({ settings => $settings, timestamp => $timestamp, scope => $time_scope });
	my ($t, $t2) = ( $window->{'start'}, $window->{'end'} );

	my $map = $c->param('map');

	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my ($main_map,$home_bases);
	@{$main_map} = grep { $_->{'uuid'} eq ($map || '') } @{$maps};
	# the picker lists the measured maps (a guessed gap is drawn, but not offered),
	# so a stale choice - or none at all - falls back to the first measured map
	@{$main_map} = grep { !$_->{'guessed'} } @{$maps} unless $main_map->[0];
	unless ($main_map->[0]) { $c->render(json => { error => 'no measured maps yet', all_maps => [], settings => $settings }); return; }

	my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $main_map->[0]->{'f'}, app => $main_map->[0]->{'app'}, type => $main_map->[0]->{'type'} });
	$main_map = $main_map->[0];
	$main_map->{'f'} = $destination . $asset;
	&travel_map_home_plate($main_map);

	$main_map->{'original_scale'} = $main_map->{'scale'}->{'last'}->{'x'} - $main_map->{'scale'}->{'first'}->{'x'};

	# A legend is metres once converted, but a map can carry a text legend (an
	# older save, or a conversion that failed) and the bar can be missing: the
	# divide is only meaningful when both are numbers above zero, and the client
	# reads a 0 as "no scale", which is the honest answer.
	my $scale_legend = $main_map->{'scale'}->{'legend'};
	$scale_legend = &map_legend_metres($scale_legend) if defined $scale_legend && $scale_legend =~ /[a-zA-Z]/;
	$scale_legend = 0 unless defined $scale_legend && $scale_legend =~ /^\s*[0-9.]+\s*$/;
	$main_map->{'ppm'} = ($scale_legend > 0 && $main_map->{'original_scale'} > 0) ? $main_map->{'original_scale'} / $scale_legend : 0;
	$main_map->{'mpp'} = ($scale_legend > 0 && $main_map->{'original_scale'} > 0) ? $scale_legend / $main_map->{'original_scale'} : 0;
	my $proxies = {
		current_map => $main_map,
		near => [],
		far => [],
		here => {},
		scope => $time_scope,
		start_time => $t,
		end_time => $t2
	};
	# every measured map for the pan-able engine, and the machine's current
	# position (the 'temporary' row) so the view opens on it when there is one.
	# Guesses ride along only while the guess toggle is on.
	$proxies->{'all_maps'} = &travel_atlas_maps($maps, ($settings->{'guess_enabled'} eq 'enabled'));
	my $here = &travel_here_position();
	$proxies->{'position'} = $here;
	# What the distances are measured from: where this machine is now (the red
	# marker), else the house's own plate, else the measured map's anchor. A map's
	# anchor is only a georeference - a landmark can be named there - so it is the
	# last resort, not the definition of "how far away".
	my $origin;
	my $origin_label;
	my $origin_kind = 'map';
	if ( $here && $here->{'latitude'} && $here->{'longitude'} ) {
		$origin = { latitude => $here->{'latitude'} + 0, longitude => $here->{'longitude'} + 0 };
		$origin_label = 'You are here';
		$origin_kind = 'here';
	}
	unless ($origin) {
		my $house = eval { return decode_json( &subs::setting_grabber({ app => 'me', setting => 'home_plate' }) // '' ) } || {};
		if ( $house->{'latitude'} && $house->{'longitude'} ) {
			$origin = { latitude => $house->{'latitude'} + 0, longitude => $house->{'longitude'} + 0 };
			$origin_label = 'Home';
			$origin_kind = 'home';
		}
	}
	my $plate = $main_map->{'home_plate'} || {};
	unless ($origin) {
		if ( $plate->{'latitude'} && $plate->{'longitude'} ) {
			$origin = { latitude => $plate->{'latitude'} + 0, longitude => $plate->{'longitude'} + 0 };
			$origin_label = $plate->{'formatted_legend'} || $main_map->{'name'} || '';
		}
	}
	$proxies->{'origin'} = $origin ? { %{$origin}, kind => $origin_kind, label => $origin_label } : undef;
	my $locations = [];
	if ($settings->{'home_plate_enabled'} eq 'enabled') {
		my $home_plates = &subs::db_select('settings', undef, { setting => 'home_plate' })->hashes;

		foreach my $hp ( @{$home_plates} ) {
			my $ho = eval { return decode_json $hp->{'value'} } || {};
			$ho->{'app'} = $hp->{'app'};
			push @{$locations}, $ho;
		}
	}
	else {
		my $q;
		if ($settings->{'search'}) {
			$q = &subs::db_query('select * from continent where timestamp >= ? and timestamp <= ? and app like ?', $t, $t2, '%' . &subs::unformat_name($settings->{'search'}));
		} else {
			$q = &subs::db_query('select * from continent where timestamp >= ? and timestamp <= ?', $t, $t2);
		}
		$locations = $q->hashes;
	}

	# A filed fix carries its appointment's uuid as a prefix; a track is drawn only
	# inside one appointment, so fixes from different sessions are never joined.
	# running is an overlap, not a null stop: a span begun with a duration
	# carries its scheduled end in stop_timestamp while it runs.
	my $appt_rows = &subs::db_query('select uuid from appointments where (timestamp between ? and ?) or (stop_timestamp between ? and ?) or (((stop_timestamp is null or stop_timestamp = \'\') or stop_timestamp > ?) and type in (?,?) and timestamp > 0 and timestamp <= ?)', $t, $t2, $t, $t2, $t, 'start', 'record', $t2)->hashes;
	my %travel_appt_uuid = map { $_->{'uuid'} => 1 } @{$appt_rows};

	# One appointment can hold fixes from more than one device: a tablet left in
	# the house files jittering rows while the phone carried on the walk files the
	# walk. One track is drawn per appointment, and it is the track the carrier
	# rule makes - the device that went somewhere, handing over to the next moving
	# device when that one goes quiet - so the stationary device cannot zigzag it
	# and a dead battery does not cut the trip in half.
	my %travel_carrier;
	{
		my %by_appt;
		foreach my $sl ( @{$locations} ) {
			$sl->{'appointment_uuid'} = &travel_appointment_uuid($sl->{'uuid'}, \%travel_appt_uuid);
			push @{$by_appt{ $sl->{'appointment_uuid'} }}, $sl if $sl->{'appointment_uuid'};
		}
		foreach my $appt ( keys %by_appt ) {
			my $track = &subs::carrier_track( $by_appt{$appt} );
			$travel_carrier{$appt} = { map { $_->{'uuid'} => 1 } grep { $_->{'uuid'} } @{ $track->{'fixes'} } };
		}
	}

	&subs::setting_setter({ app => 'travel', setting => 'time_scope', value => $time_scope });

	my $universal_settings = {};
	$main_map->{'home_plate'}->{'app'} = $main_map->{'home_plate'}->{'legend'};

	foreach my $sl (@{$locations}) {
		# the fixes that make the track on this appointment; the map draws them as
		# one line and ignores the others' jitter. The uuid was matched in the
		# pre-pass above, before any two devices' rows were grouped. A row in an
		# appointment is explicitly 0 or 1: the map must be able to tell "the other
		# device" from "not part of a track at all", which a missing key cannot say.
		if ($sl->{'appointment_uuid'}) {
			my $set = $travel_carrier{ $sl->{'appointment_uuid'} };
			$sl->{'carrier'} = ( $set && $sl->{'uuid'} && $set->{ $sl->{'uuid'} } ) ? 1 : 0;
		}
		$universal_settings->{$sl->{'app'}} = &subs::settings_grabber({ app => $sl->{'app'} }) unless $universal_settings->{$sl->{'app'}};
		$sl->{'settings'} = $universal_settings->{$sl->{'app'}};
		# the map says a name the way the rest of the app does (the grouped marker's
		# list reads straight off this)
		$sl->{'name'} = &subs::format_name($sl->{'settings'}->{'name'} || $sl->{'app'});
		next if &subs::app_hidden_now($sl->{'app'});
		# how far the place lies from the origin above, in the words a person
		# would use - the same rule on a phone, a desktop and a test
		if ( $origin && $sl->{'latitude'} && $sl->{'longitude'} ) {
			my $offset = &subs::geodesic_offset(
				$origin->{'latitude'}, $origin->{'longitude'},
				$sl->{'latitude'}, $sl->{'longitude'}
			);
			$sl->{'distance'} = sprintf( '%.2f', $offset->{'metres'} );
			# standing on it is not a direction: a place within 10 m is "here"
			if ( $offset->{'metres'} < 10 ) {
				$sl->{'here'} = 1;
			}
			else {
				$sl->{'distance_label'} = &subs::travel_distance_phrase( $offset->{'metres'} );
				$sl->{'direction'} = $offset->{'bearing'};
				$sl->{'direction_label'} = &subs::travel_compass( $offset->{'bearing'} );
			}
		}
		$sl->{'home_plate'} = $plate;

		push @{$proxies->{'near'}}, $sl;
	}

	# nearest first is the order a person reads the list in
	@{$proxies->{'near'}} = sort {
		( defined $a->{'distance'} && defined $b->{'distance'} )
			? $a->{'distance'} <=> $b->{'distance'}
			: ( defined $a->{'distance'} ? -1 : ( defined $b->{'distance'} ? 1 : 0 ) )
	} @{$proxies->{'near'}};
	# one row per place: an app's fixes at the same spot are one place to go, as
	# the map already treats them
	$proxies->{'near'} = &subs::travel_collapse_places( $proxies->{'near'}, 50 );

	push @{$proxies->{'near'}}, $main_map->{'home_plate'};
	$proxies->{'here'} = $main_map->{'home_plate'};

	$proxies->{'html'} = $c->render_to_string(
		template => 'travel/proxy',
		proxies => $proxies,
		start_time => $t,
		end_time => $t2,

	);
	$proxies->{'settings'} = $settings;
	$c->render(json => $proxies);
}

# GET /manager/travel/basemap?name=<archive>
# The house's own vector basemap: a PMTiles archive built from an OSM extract by
# scripts/osm_basemap.pl and staged in basemaps/ (a build artifact, gitignored,
# like releases/). A PMTiles reader opens it by byte range - header, directory,
# then one tile - so Range is the normal request here, not an optimisation, and
# the whole archive answers the same URL. Nothing here reaches the internet.
sub action_34017 {
	my $c = shift;
	my $dir = &subs::basemaps_dir();
	my $asked = $c->param('name');
	# no name is "the house's basemap": the newest one staged, so a map URL need
	# not know which county was built last
	my $name = ( defined $asked && length $asked )
		? &subs::path_name($asked)
		: &subs::basemap_newest($dir);
	my $file = length $name ? $dir . '/' . $name . '.pmtiles' : '';
	unless ( length $file && -f $file ) {
		$c->res->code(404);
		$c->res->headers->content_type('text/plain; charset=utf-8');
		$c->render(text => ( length $name ? 'No basemap named ' . $name . '.' : 'No basemap is staged.' )
			. " Build one with: perl scripts/osm_basemap.pl --all\n");
		return;
	}
	my $size = -s $file;
	my ($start, $length) = &subs::basemap_range_plan($c->req->headers->range, $size);
	unless ( defined $start ) {
		$c->res->code(416);
		$c->res->headers->content_range('bytes */' . ( defined $size ? $size : 0 ));
		$c->res->headers->accept_ranges('bytes');
		$c->res->body('');
		return;
	}
	my $code = ( $start == 0 && $length == $size ) ? 200 : 206;
	open my $fh, '<:raw', $file or do { $c->rendered(500); return; };
	unless ( seek( $fh, $start, 0 ) ) { close $fh; $c->rendered(500); return; }
	$c->res->code($code);
	$c->res->headers->content_type('application/vnd.pmtiles');
	$c->res->headers->accept_ranges('bytes');
	$c->res->headers->content_length($length);
	$c->res->headers->content_range('bytes ' . $start . '-' . ( $start + $length - 1 ) . '/' . $size)
		if $code == 206;
	# the archive is rebuilt in place by the script, so a cached copy is stale
	$c->res->headers->cache_control('private, no-cache');
	my $remaining = $length;
	my $chunk = 256 * 1024;
	my $emit;
	$emit = sub {
		if ( $remaining <= 0 ) { close $fh; $c->write(''); return; }
		my $want = $remaining < $chunk ? $remaining : $chunk;
		my $buf = '';
		my $got = read( $fh, $buf, $want );
		if ( !defined $got || $got <= 0 ) { close $fh; $c->write(''); return; }
		$remaining -= $got;
		$c->write( $buf, $emit );
	};
	$emit->();
	return;
}

# GET /manager/travel/world
# The virtual world's own page. It is rendered into an iframe inside the Travel
# window rather than into the panel: A-Frame brings its own three.js, styles and
# globals, and none of that may touch the manager. The page itself is inert; the
# parent posts the scene to it once A-Frame is loaded.
sub action_34301 {
	my $c = shift;
	$c->render( template => 'travel/world', layout => undef );
}

# POST /manager/travel/libs_install?what=cesium|basemap|aframe|all
# Three views need a library the tree does not ship, and the note that says so
# named a terminal command. A phone has no terminal, so the note carries an
# Install button instead: the house runs that script on itself and answers with
# what it said. Only these three scripts can be asked for, by name.
my %travel_libs_script = (
	cesium  => 'fetch_cesium.sh',
	basemap => 'fetch_basemap_libs.sh',
	aframe  => 'fetch_aframe.sh',
);

sub action_34302 {
	my $c = shift;
	my $what = lc( $c->param('what') // '' );
	my @want = $what eq 'all' ? sort keys %travel_libs_script : ( $what );
	unless ( @want && !grep { !$travel_libs_script{$_} } @want ) {
		$c->res->code(400);
		return $c->render( json => { ok => 0, error => 'unknown library' } );
	}
	# the scripts find the tree themselves (dirname $0/..), and every boot path
	# has chdir'd to the tree, so the path is relative to cwd
	$c->inactivity_timeout(300);
	my @done;
	my $tail = '';
	foreach my $name (@want) {
		my $script = 'scripts/' . $travel_libs_script{$name};
		unless ( -f $script ) {
			return $c->render( json => { ok => 0, what => $name, output => $tail,
			                             error => $script . ' is missing' } );
		}
		my $output = '';
		if ( open(my $fh, '-|', 'sh', $script) ) {
			local $/;
			$output = <$fh> // '';
			close $fh;
		}
		my $code = $? ? ( $? >> 8 ) : 0;
		$tail = &travel_libs_output_tail($output);
		unless ( $code == 0 ) {
			return $c->render( json => { ok => 0, what => $name, output => $tail,
			                             error => $travel_libs_script{$name} . " exited $code" } );
		}
		push @done, $name;
	}
	return $c->render( json => { ok => 1, what => join(',', @done), output => $tail } );
}

# POST /manager/travel/branches
# "Find branches" on a pattern home-plate flag: the person types a brand and the
# house asks OpenStreetMap for the shops around a point. Overpass is a public,
# slow service, so the trimmed answer is cached for a week; a second press on the
# same plate costs no request. The brand only ever reaches the query escaped -
# quotemeta and a quoted string - never as raw text.
sub action_54031 {
	my $c = shift;
	my $brand = $c->param('brand') // '';
	# control characters have no place in a store name, and trimming them can
	# leave the field empty, which is the same as not having typed one
	$brand =~ s/[\x00-\x1f\x7f]//g;
	$brand =~ s/^\s+|\s+$//g;
	return $c->render(json => { error => 'type a brand to search for' })
		unless length $brand && length($brand) <= 80;

	my $lat_raw = $c->param('lat') // '';
	my $lon_raw = $c->param('lon') // '';
	$lat_raw =~ s/^\s+|\s+$//g;
	$lon_raw =~ s/^\s+|\s+$//g;
	my $lat = ($lat_raw =~ /^-?\d+(?:\.\d+)?$/) ? 0 + $lat_raw : undef;
	my $lon = ($lon_raw =~ /^-?\d+(?:\.\d+)?$/) ? 0 + $lon_raw : undef;
	return $c->render(json => { error => 'that place is not valid' })
		unless defined $lat && defined $lon && $lat >= -90 && $lat <= 90 && $lon >= -180 && $lon <= 180;

	my $radius = 50000;
	my $radius_raw = $c->param('radius');
	if (defined $radius_raw && length $radius_raw) {
		return $c->render(json => { error => 'the radius is not valid' })
			unless $radius_raw =~ /^\d+$/;
		$radius = 0 + $radius_raw;
		return $c->render(json => { error => 'the radius is outside 1 to 200 km' })
			unless $radius >= 1000 && $radius <= 200000;
	}
	# defensive: the query never carries a radius outside the contract, even if
	# a caller reaches this action by a path that skipped the check above
	$radius = 1000 if $radius < 1000;
	$radius = 200000 if $radius > 200000;

	my $key = lc($brand) . '|' . sprintf('%.3f,%.3f', $lat, $lon) . '|' . $radius;
	my $week = 7 * 24 * 60 * 60 * 1000;
	my $cached = eval { &subs::cache_get({ app => 'travel', context => 'home_plate_branches', subcontext => $key }) };
	if (ref $cached eq 'HASH' && ref $cached->{'branches'} eq 'ARRAY'
		&& (($cached->{'at'} || 0) + 0) > &subs::rightNow() - $week) {
		$c->render(json => { branches => $cached->{'branches'} });
		return;
	}

	my $escaped = &subs::plate_branch_escape($brand);
	my $at = sprintf('%.7f', $lat) . ',' . sprintf('%.7f', $lon);
	my $query = "[out:json][timeout:25];\n"
		. "(\n"
		. '  nwr["brand"~"^' . $escaped . '$",i](around:' . $radius . ',' . $at . ");\n"
		. '  nwr["name"~"' . $escaped . '",i](around:' . $radius . ',' . $at . ");\n"
		. ");\n"
		. "out center tags;\n";

	my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 30, request_timeout => 35);
	my $res = eval { $ua->post('https://overpass-api.de/api/interpreter' => form => { data => $query })->result };
	unless ($res && $res->is_success) {
		$c->render(json => { error => 'the branch lookup did not answer' });
		return;
	}
	my $body = eval { $res->json } || {};
	my @branches;
	foreach my $el ( @{ (ref $body eq 'HASH' && ref $body->{'elements'} eq 'ARRAY') ? $body->{'elements'} : [] } ) {
		next unless ref $el eq 'HASH';
		my $tags = ref $el->{'tags'} eq 'HASH' ? $el->{'tags'} : {};
		my $center = ref $el->{'center'} eq 'HASH' ? $el->{'center'} : {};
		my $el_lat = $el->{'lat'} // $center->{'lat'};
		my $el_lon = $el->{'lon'} // $center->{'lon'};
		next unless defined $el_lat && defined $el_lon;
		my $name = $tags->{'name'} // $tags->{'brand'} // $tags->{'operator'} // $tags->{'shop'} // $brand;
		$name =~ s/^\s+|\s+$//g;
		push @branches, {
			name => $name,
			brand => ($tags->{'brand'} // $brand),
			lat => 0 + $el_lat,
			lon => 0 + $el_lon,
			id => (defined $el->{'id'} ? $el->{'id'} : ''),
		};
	}
	my $kept = &subs::plate_branch_dedupe(\@branches, 150);
	# nearest first is the order a person reads a list in
	my @sorted = map { $_->[1] }
		sort { $a->[0] <=> $b->[0] }
		map { [ &subs::geodesic_offset($lat, $lon, $_->{'lat'}, $_->{'lon'})->{'metres'}, $_ ] }
		@{ $kept };

	eval { &subs::cache_set({ app => 'travel', context => 'home_plate_branches', subcontext => $key, warranty => '-7d' }, { at => &subs::rightNow(), branches => \@sorted }) };
	$c->render(json => { branches => \@sorted });
}

# The last few lines a script printed: enough for a person to see it worked, and
# for a failure to say why, without carrying a build log into a phone's page.
sub travel_libs_output_tail {
	my ($text) = @_;
	my @lines = grep { /\S/ } split /\n/, ( $text // '' );
	splice( @lines, 0, @lines - 6 ) if @lines > 6;
	return join( "\n", @lines );
}

# GET /manager/travel/branches
# The read half of the branch search: the Guide's voice action is a GET, while
# the map's Find branches button keeps its POST. Both run the same lookup, and
# a request with no brand answers before any network call.
sub action_54032 {
	my $c = shift;
	return &action_54031($c);
}

# GET /manager/travel/heading
# The compass's true north: the phone's rotation vector through the device
# bridge, turned into a clockwise heading. The browser's own absolute orientation
# is the fast path; this is what answers when the WebView reports none, and what
# a tap on the rose asks for. A phone with no rotation vector, or a manager that
# is not the phone itself, says so rather than answering zero.
sub action_54321 {
	my $c = shift;
	my $heading = &subs::sensor_phone_heading(600);
	$heading = { ok => 0, type => 'rotation_vector', error => 'bridge_unavailable' }
		unless ref $heading eq 'HASH';
	$c->render(json => $heading);
}

# GET /manager/travel/uwb
# The phone's ultra-wideband radio, as the Travel view asks for it. The bridge
# method is fixed here so the executor only has to reach the path; it reads the
# radio's state and starts no ranging session.
sub action_99839 {
	my $c = shift;
	my $result = eval { &subs::device_call('uwb.status', {}, 4) };
	unless (ref $result eq 'HASH') {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, result => $result });
}

# The view the Travel window is looking at, from the bounds the client sent:
# nw_lat/nw_lon/se_lat/se_lon (the same corners the engine hands viewBounds),
# with minLat/maxLat/minLon/maxLon accepted for a caller that uses guess_gap's
# spelling. A box that is not a real box is no view at all.
sub travel_look_view_from {
	my ($c) = @_;
	my $nw_lat = $c->param('nw_lat');
	my $nw_lon = $c->param('nw_lon');
	my $se_lat = $c->param('se_lat');
	my $se_lon = $c->param('se_lon');
	if (!(defined $nw_lat && length $nw_lat && defined $se_lat && length $se_lat)) {
		$nw_lat = $c->param('maxLat');
		$nw_lon = $c->param('minLon');
		$se_lat = $c->param('minLat');
		$se_lon = $c->param('maxLon');
	}
	my %view = (
		nw => { lat => 0 + ($nw_lat // 0), lon => 0 + ($nw_lon // 0) },
		se => { lat => 0 + ($se_lat // 0), lon => 0 + ($se_lon // 0) },
		z  => 0 + ($c->param('z') // 15),
		provider => $c->param('provider') // '',
	);
	return undef unless &subs::travel_look_key(
		$view{'nw'}{'lat'}, $view{'nw'}{'lon'},
		$view{'se'}{'lat'}, $view{'se'}{'lon'},
		$view{'z'}
	);
	return \%view;
}

# Whether a measured map (not a guess) covers the middle of a view's ground.
sub travel_look_placed {
	my ($view) = @_;
	my $mid_lat = ($view->{'nw'}{'lat'} + $view->{'se'}{'lat'}) / 2;
	my $mid_lon = ($view->{'nw'}{'lon'} + $view->{'se'}{'lon'}) / 2;
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	foreach my $map ( @{$maps} ) {
		next if $map->{'guessed'};
		&travel_map_home_plate($map);
		my $bounds = &travel_map_bounds($map);
		next unless $bounds;
		return 1 if $mid_lat <= $bounds->{'nw'}{'lat'} && $mid_lat >= $bounds->{'se'}{'lat'}
			&& $mid_lon >= $bounds->{'nw'}{'lon'} && $mid_lon <= $bounds->{'se'}{'lon'};
	}
	return 0;
}

# The saved Travel looks: the ground a Travel window settled on, kept a year
# and refreshed whenever the person looks at the same ground again. A look is
# one cache row keyed by the tile cell at the view's rounded zoom, so panning
# a metre does not make a second look. POST saves (or refreshes) the look;
# GET lists the live ones.
# POST /manager/travel/look
sub action_99000 {
	my $c = shift;
	my $view = &travel_look_view_from($c);
	unless ($view) {
		$c->render(json => { error => 'no view of the ground was given' });
		return;
	}
	# what the house knows about this ground, for the look's own record: how
	# many fixes sit in the box, how many visits they belong to, and whether a
	# measured map already covers it
	my $context = &subs::travel_look_context($view);
	my $look = {
		%{$view},
		placed => &travel_look_placed($view),
		fixes => $context->{'fixes'},
		visits => $context->{'visits'},
		name => $c->param('name') // '',
	};
	my $saved = &subs::travel_look_save($look);
	unless ($saved) {
		$c->render(json => { error => 'the look could not be saved' });
		return;
	}
	$c->render(json => { ok => 1, look => $saved });
}

# GET /manager/travel/look
# The read half of the saved looks: the live looks on this device, newest
# first. A cached warranty is checked here and now, not only when the alarm
# sweeps the table.
sub action_99001 {
	my $c = shift;
	my $looks = &subs::travel_look_list({ limit => $c->param('limit') });
	$c->render(json => { ok => 1, looks => $looks });
}

# The facts the Travel AI panel is given about the ground on screen: the
# measured maps and places inside the view, and the saved look for the same
# cell. Names and counts only - the bounds the client sent name the box and
# the tile cell, and are never put into the prompt text.
sub travel_ai_facts {
	my ($view) = @_;
	my $maps = eval { decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my $hidden = eval { decode_json &subs::setting_grabber({ app => 'travel', setting => 'hidden_maps' }) } || [];
	my %hide = map { $_ => 1 } @{ $hidden || [] };
	my @in_maps;
	foreach my $map ( @{ $maps || [] } ) {
		next unless ref $map eq 'HASH';
		next if $hide{ $map->{'uuid'} // '' };
		&travel_map_home_plate($map);
		my $bounds = &travel_map_bounds($map);
		next unless $bounds;
		my $inside = $bounds->{'nw'}{'lat'} >= $view->{'se'}{'lat'}
			&& $bounds->{'se'}{'lat'} <= $view->{'nw'}{'lat'}
			&& $bounds->{'se'}{'lon'} >= $view->{'nw'}{'lon'}
			&& $bounds->{'nw'}{'lon'} <= $view->{'se'}{'lon'};
		next unless $inside;
		push @in_maps, {
			name => ($map->{'name'} // $map->{'file'} // ''),
			guessed => ($map->{'guessed'} ? 1 : 0),
		};
	}
	my @in_places;
	my $places = eval { &subs::travel_place_list() } || [];
	foreach my $p ( @{ $places || [] } ) {
		next unless ref $p eq 'HASH';
		next unless &subs::travel_ai_view_has($view, $p->{'lat'}, $p->{'lon'});
		push @in_places, { name => ($p->{'name'} // $p->{'app'} // ''), app => ($p->{'app'} // '') };
	}
	my $looks = eval { &subs::travel_look_list({ limit => 200 }) } || [];
	my ($look) = grep { ref $_ eq 'HASH' && ($_->{'key'} // '') eq ($view->{'key'} // '') } @{ $looks || [] };
	return {
		view_key => $view->{'key'},
		zoom => $view->{'z'},
		provider => $view->{'provider'},
		maps => \@in_maps,
		places => \@in_places,
		look => $look,
	};
}

# The Travel AI panel: one question about the ground the Travel window is
# showing. The facts about the view are gathered here and the model call runs
# in a child (the Guide's pattern), so a slow answer never holds the worker.
# POST /manager/travel/ask
sub action_99002 {
	my $c = shift;
	my $view = &subs::travel_ai_view($c);
	unless ($view) {
		$c->render(json => { error => 'no view of the ground was given' });
		return;
	}
	my $question = &subs::travel_ai_question($c->param('question'));
	unless (length $question) {
		$c->render(json => { error => 'ask a question about the map first' });
		return;
	}
	my $facts = &travel_ai_facts($view);
	&subs::render_in_subprocess($c, sub {
		return &subs::travel_ai_ask($facts, $question);
	}, sub {
		my ($c, $r) = @_;
		$r = {} unless ref $r eq 'HASH';
		$c->render(json => {
			answer => ($r->{'answer'} // ''),
			error => $r->{'error'},
			role => $r->{'role'},
			context_used => ($r->{'context_used'} || {}),
		});
	});
}

# A named place's real ground: OpenStreetMap's boundary polygon(s) for a place
# the person names, as plate areas, so a home plate can be made without
# tracing its edge by hand. One Overpass query across the boundary-like tags
# (boundary, park/nature reserve, forest/conservation landuse, wood/wetland)
# with `out geom`; a seven-day cache holds the answer, the same pattern the
# branch lookup uses. A place Overpass has no boundary for answers an empty
# list and says so - it never falls back to a guessed circle.
# POST /manager/travel/place_shape
sub action_99003 {
	my $c = shift;
	my $name = &subs::travel_place_clean_name($c->param('name'));
	return $c->render(json => { error => 'type a place name to find' }) unless length $name;
	my $centre = &subs::travel_place_centre($c->param('lat'), $c->param('lon'));
	if (!defined $centre && (defined $c->param('lat') || defined $c->param('lon'))) {
		return $c->render(json => { error => 'that place is not valid' });
	}
	my $radius = &subs::travel_place_radius($c->param('radius'));
	if (!defined $radius) {
		return $c->render(json => { error => 'the radius is not valid' });
	}
	my ($places, $err, $cached) = &travel_place_shape_lookup($name, $centre, $radius);
	if (defined $err) {
		return $c->render(json => { error => $err });
	}
	my $exact = &subs::travel_place_exact($places, $name);
	$c->render(json => {
		ok => 1,
		name => $name,
		places => $places,
		exact => (ref $exact eq 'ARRAY' ? scalar @{$exact} : 0),
		cached => ($cached ? 1 : 0),
		none => (@{$places} ? 0 : 'no boundary was found for that place on OpenStreetMap'),
	});
}
# The lookup itself, shared by the find route and the plate route: a seven-day
# cache under travel_place_shape, else one Overpass query. Returns
# ($places, undef, $from_cache) or (undef, $error, 0).
sub travel_place_shape_lookup {
	my ($name, $centre, $radius) = @_;
	my $key = &subs::travel_place_cache_key($name, $centre, $radius);
	my $week = 7 * 24 * 60 * 60 * 1000;
	my $cached = eval { &subs::cache_get({ app => 'travel', context => 'travel_place_shape', subcontext => $key }) };
	if (ref $cached eq 'HASH' && ref $cached->{'places'} eq 'ARRAY'
		&& (($cached->{'at'} || 0) + 0) > &subs::rightNow() - $week) {
		return ($cached->{'places'}, undef, 1);
	}
	my $query = &subs::travel_place_query($name, $centre, $radius);
	return (undef, 'that name cannot be searched', 0) unless length $query;
	my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 30, request_timeout => 35);
	my $res = eval { $ua->post('https://overpass-api.de/api/interpreter' => form => { data => $query })->result };
	return (undef, 'the place lookup did not answer', 0) unless ($res && $res->is_success);
	my $body = eval { $res->json } || {};
	my $places = &subs::travel_place_parse($body);
	eval { &subs::cache_set({ app => 'travel', context => 'travel_place_shape', subcontext => $key, warranty => '-7d' }, { at => &subs::rightNow(), places => $places }) };
	return ($places, undef, 0);
}

# A named place becomes a home-plate duty: the place's OpenStreetMap boundary
# is written into the app's home_plate_duties with the chosen placement
# (within = arriving, without = leaving) and action (start, record, stop), in
# the same shape the map's own flag writes. Existing navigation_automation on
# every GPS fix then starts and stops the app on enter/leave; nothing here is
# a second geofence. The name is looked up with the slice 3 helper unless
# explicit `areas` are handed in; the peers are relayed the settings row the
# way the configure plate save relays it.
# POST /manager/travel/plate_from_place
sub action_99004 {
	my $c = shift;
	my $app = lc($c->param('app') // '');
	$app =~ s/^\s+|\s+$//g;
	return $c->render(json => { error => 'an app is needed' }) unless length $app && $app =~ /^[a-z0-9_\-]+$/;
	my $name = &subs::travel_place_clean_name($c->param('name'));
	my $raw_areas = $c->param('areas');
	my $areas;
	if (defined $raw_areas && length $raw_areas) {
		$areas = eval { decode_json $raw_areas };
		unless (ref $areas eq 'ARRAY' && @{$areas}) {
			return $c->render(json => { error => 'that ground is not valid' });
		}
	}
	return $c->render(json => { error => 'that app is hidden' }) if &subs::app_hidden_now($app);
	my ($placement, $action) = &subs::travel_duty_behaviour($c->param('placement'), $c->param('action'));
	my $source = $c->param('source') // '';
	if (!defined $areas) {
		return $c->render(json => { error => 'type a place name to find' }) unless length $name;
		my $centre = &subs::travel_place_centre($c->param('lat'), $c->param('lon'));
		if (!defined $centre && (defined $c->param('lat') || defined $c->param('lon'))) {
			return $c->render(json => { error => 'that place is not valid' });
		}
		my $radius = &subs::travel_place_radius($c->param('radius'));
		return $c->render(json => { error => 'the radius is not valid' }) unless defined $radius;
		my ($places, $err) = &travel_place_shape_lookup($name, $centre, $radius);
		if (defined $err) {
			return $c->render(json => { error => $err });
		}
		unless (ref $places eq 'ARRAY' && @{$places}) {
			return $c->render(json => { error => 'no boundary was found for that place on OpenStreetMap' });
		}
		my $exact = &subs::travel_place_exact($places, $name);
		my ($pick);
		if ($c->param('id')) {
			(my $want = $c->param('id')) =~ s/^\s+|\s+$//g;
			($pick) = grep { ("$_->{'id'}" // '') eq $want } @{$places};
		}
		$pick ||= $exact->[0] if ref $exact eq 'ARRAY' && @{$exact} == 1;
		$pick ||= $places->[0] if scalar @{$places} == 1;
		unless ($pick) {
			# several places share the name: answer them so the person picks one
			$c->render(json => {
				ok => 0,
				ambiguous => [ map { { id => $_->{'id'}, name => $_->{'name'}, kind => $_->{'kind'}, area_m2 => $_->{'area_m2'} } } @{$places}[ 0 .. (@{$places} > 10 ? 9 : $#{$places}) ] ],
				places => $places,
			});
			return;
		}
		$areas = $pick->{'areas'};
		$name = $pick->{'name'} if defined $pick->{'name'} && length $pick->{'name'};
		$source = 'osm:' . $pick->{'id'} unless length $source;
		$source = 'osm:' . $pick->{'id'} if defined $pick->{'id'} && $c->param('id');
	}
	my $plate = &subs::travel_duty_build({
		app => $app,
		name => $name,
		areas => $areas,
		placement => $placement,
		action => $action,
		device => $c->param('device'),
		source => (length $source ? $source : 'osm'),
	});
	unless (defined $plate && &subs::travel_duty_ok($plate)) {
		return $c->render(json => { error => 'that place has no usable ground to make a plate from' });
	}
	my $duties = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate_duties' }) } || [];
	my $merged = &subs::travel_duty_merge($duties, $plate);
	&subs::setting_setter({ app => $app, setting => 'home_plate_duties', value => encode_json $merged });
	# the app needs a base plate for the older readers; the first ground set here is it
	my $base = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate' }) } || {};
	my $created = 0;
	if (!$base->{'latitude'}) {
		$created = 1;
		$base = {
			app => $app, type => 'home_plate', uuid => &subs::random_string_creator(22),
			timestamp => &subs::rightNow(), server_time => &subs::rightNow(),
			latitude => $plate->{'latitude'}, longitude => $plate->{'longitude'},
			name => $plate->{'name'}, source => $plate->{'source'},
		};
		&subs::setting_setter({ app => $app, setting => 'home_plate', value => encode_json $base });
	}
	# tell the other machines the duty changed, as the configure plate save does
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::remote_relay_request($c, { dissemination => 'yes' }); };
	}, { name => 'home place plate relay' });
	$c->render(json => {
		ok => 1,
		saved => 1,
		app => $app,
		name => $plate->{'name'},
		plate => $plate,
		created => $created,
	});
}

# The usual paths and one-time spots derived from the recorded fixes: the
# ground walked on several days, the edges between its cells that were walked
# several times, and the spots seen on exactly one day. The build is bounded
# (90 days, 5000 fixes) and cached for a day; GET reads the summary, POST
# rebuilds it.
# GET /manager/travel/paths
sub action_99006 {
	my $c = shift;
	my $summary = &subs::travel_paths_summary({ now => $c->param('now') });
	$c->render(json => { ok => 1, paths => $summary });
}

# POST /manager/travel/paths
sub action_99005 {
	my $c = shift;
	my $summary = &subs::travel_paths_summary({ now => $c->param('now') });
	my $places = eval { &subs::travel_place_list() } || [];
	my $named = &subs::travel_paths_named($summary, $places);
	$c->render(json => { ok => 1, paths => $summary, named => $named });
}

1;
