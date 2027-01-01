package Manager;

# manager_misc: route actions moved out of Manager.pl, one sub per route so a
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
use JawnOS::Platform::Process ();
use Number::Format qw/:subs/;
use SQL::Abstract;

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

# POST /manager/take_picture
sub action_832 {
	my $c = shift;
	my $timestamp = &timestamp_adjuster($c);
	my $camera = $c->param('camera');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my ($file,$ocr);
	# A native capture (window.JawnCamera) is handed over as a small reference to
	# a file the app already wrote; the bytes never travel through the WebView.
	my $native_path = $c->param('native_path') || '';
	# A native capture can carry the page's own orientation reading through the
	# pending capture; validate it here once and let it ride on the same data the
	# deferred duty would keep.
	my $orientation = &subs::camera_orientation_reading(
		$c->param('heading'), $c->param('pitch'), $c->param('roll'), $c->param('heading_source')
	);
	my $data = {
		app => $app,
		timestamp => $timestamp,
		camera => $camera,
		uuid => $uuid,
		native_path => $native_path,
		native_kind => $c->param('native_kind'),
		native_name => $c->param('native_name'),
		native_mime => $c->param('native_mime'),
		duty => 'image',
		duuid => &subs::random_string_creator(),
		%{$orientation}
	};
	# A capture that has already happened cannot be deferred as a future duty:
	# the staged file must be claimed now or the app's cache may clear it.
	if (!length $native_path && $timestamp >= &subs::rightNow() + 1000) {
		my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0];
		my $duties = eval { return decode_json $appt->{'duties'} } || [];
		push @{$duties}, $data;
		@{$duties} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$duties};
		my $next_duty = $duties->[0]->{'timestamp'};
		my $jduties = encode_json $duties;
		&subs::db_update('appointments', { duties => $jduties, next_duty => $next_duty, server_time => &subs::rightNow() }, { app => $app, uuid => $uuid });
		&subs::appt_alarm_setter(&subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0]);
	}
	else {
		($file,$ocr) = &take_picture($c,$data);
	}
	&Websocket::send('server', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $data->{'uuid'} || $uuid)});
	# The capture is filed and sealed by the time take_picture returns. Tell the
	# peers now, while this machine is up, instead of waiting for the next sync
	# beat; a denial wrote nothing and stays quiet. Naming appointments gives the
	# photo the one capped slot a phone peer has.
	eval { &subs::remote_available_announce_action($c, { newest => &subs::rightNow(), table => 'appointments' }) }
		unless (($file // '') eq 'denial');
	$c->render(json => { files => $file, ocr => $ocr, uuid => $data->{'uuid'} || $uuid });
}

# Claim unclaimed media onto an appointment: each named file row moves from its
# holder onto the chosen appointment, and a holder emptied by the move is
# deleted. The media itself stays where it was sealed; only the row moves.
# `holder` names which app's pool the rows come from - the Camera app by
# default, or the Scan app's unclaimed scans.
# POST /manager/unclaimed/claim
sub action_875 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') || '');
	my $uuid = $c->param('uuid') || '';
	my $holder_app = &subs::unformat_name($c->param('holder') || 'camera') || 'camera';
	$holder_app = 'camera' unless $holder_app =~ /^(?:camera|scan)$/;
	my @file_uuids = grep { $_ } split /,/, ($c->param('file_uuids') || '');
	unless ($app && @file_uuids) { $c->render(json => { ok => 0, error => 'need app and file_uuids' }); return; }
	# the claim box hands over an app name; when no specific appointment was chosen,
	# file onto that app's most recent appointment row
	if (!$uuid) {
		my $latest = &subs::db_query('select uuid from appointments where app=? and uuid is not null order by server_time desc limit 1', $app)->hash;
		$uuid = $latest->{'uuid'};
	}
	unless ($uuid) { $c->render(json => { ok => 0, error => 'no such appointment to claim onto' }); return; }
	my $target = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0];
	unless ($target) { $c->render(json => { ok => 0, error => 'no such appointment to claim onto' }); return; }

	my $holders = &subs::db_select('appointments', undef, { app => $holder_app, source => 'unclaimed' })->hashes || [];
	my %taken = map { $_ => 1 } @file_uuids;
	my %owner;   # file_uuid -> 1 when it is really unclaimed here
	foreach my $h ( @{$holders} ) {
		my $of = eval { return decode_json $h->{'file'} } || [];
		foreach my $f ( @{$of} ) {
			$owner{ $f->{'uuid'} } = 1;
		}
	}

	my $tf = eval { return decode_json $target->{'file'} } || [];
	my @target_files = @{$tf};
	my $claimed = 0;
	foreach my $h ( @{$holders} ) {
		my $of = eval { return decode_json $h->{'file'} } || [];
		my @orig = @{$of};
		my @move = grep { $taken{ $_->{'uuid'} } && $owner{ $_->{'uuid'} } } @orig;
		foreach my $f ( @move ) {
			$f->{'appt_uuid'} = $uuid;
			push @target_files, $f;
			$claimed++;
		}
		my @left = grep { !$taken{ $_->{'uuid'} } } @orig;
		if (@move) {
			# The holder's row must stop listing the pages before it is deleted:
			# delete_app unlinks every file its row names, so removing the holder
			# first would erase the very media the claim just moved.
			&subs::db_update('appointments', { file => encode_json(\@left), server_time => &subs::rightNow() }, { app => $holder_app, uuid => $h->{'uuid'} });
			&delete_app($holder_app, $h->{'uuid'}, $h->{'server_time'}, 'claimed') unless @left;
		}
	}

	unless ($claimed) { $c->render(json => { ok => 0, error => 'none of those files are unclaimed' }); return; }
	&subs::db_update('appointments', { file => encode_json(\@target_files), server_time => &subs::rightNow() }, { app => $app, uuid => $uuid });
	# Two new windows from one request: their timestamps are their ids, and
	# rightNow() is second-precision, so the second must not repeat the first.
	my $win_stamp = &subs::rightNow();
	&centre_view_grabber({ c => $c, app => $app, timestamp => $win_stamp, cached => 'no' });
	&centre_view_grabber({ c => $c, app => $holder_app, timestamp => $win_stamp + 1, cached => 'no' });
	$c->render(json => { ok => 1, claimed => $claimed });
}

# List the unclaimed media waiting on the Camera app: a flat, newest-first list of
# every file row held by a source=unclaimed Camera appointment, with the id pair
# /file_open needs (appt_uuid + file_uuid) and the warranty it expires on.
# GET /manager/unclaimed
sub action_933 {
	my $c = shift;
	my $holders = &subs::db_select('appointments', undef, { app => 'camera', source => 'unclaimed' })->hashes || [];
	my @items;
	foreach my $h ( @{$holders} ) {
		my $files = eval { return decode_json $h->{'file'} } || [];
		foreach my $f ( @{$files} ) {
			next unless $f && $f->{'uuid'};
			my $name = $f->{'f'} || '';
			$name =~ s{.*/}{};
			push @items, {
				file_uuid  => $f->{'uuid'},
				appt_uuid  => $h->{'uuid'},
				type       => $f->{'type'} || &file_type_recognizer($f->{'f'} || '')->{'type'} || 'file',
				name       => $name,
				server_time => $f->{'server_time'} || $h->{'server_time'} || $h->{'timestamp'} || 0,
				warranty   => $h->{'warranty'} || 0,
			};
		}
	}
	@items = sort { ($b->{'server_time'} || 0) <=> ($a->{'server_time'} || 0) } @items;
	$c->render(json => { ok => 1, items => \@items });
}

# Search appointments by the name typed in the claim box: returns the distinct
# apps whose slug matches, bounded for the dropdown, so the claim route can file
# straight onto one (the claim route resolves the newest appointment row itself).
# GET /manager/unclaimed/appointments
sub action_959 {
	my $c = shift;
	my $search = &subs::unformat_name($c->param('search') || '');
	my @out;
	if (length $search) {
		my $rows = &subs::db_query('select distinct app from appointments where app is not null and app != ? and app like ? limit 50', '', '%' . $search . '%')->hashes || [];
		foreach my $r ( @{$rows} ) {
			next unless $r->{'app'};
			push @out, { app => $r->{'app'}, name => &subs::format_name($r->{'app'}) };
		}
	}
	$c->render(json => { ok => 1, appointments => \@out });
}

# POST /manager/scan_document
sub action_1141 {
	my $c = shift;
	my $timestamp = &timestamp_adjuster($c);
	my $feed = $c->param('feed');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $scandata = {
		timestamp => $timestamp,
		feed => $feed,
		uuid => $uuid,
		app => $app,
		source => 'existing',
		duty => 'scan',
		duuid => &subs::random_string_creator()
	};
	my $file;
	if ($timestamp >= &subs::rightNow() + 1000) {
		my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0];
		my $duties = eval { return decode_json $appt->{'duties'} } || [];
		push @{$duties}, $scandata;
		@{$duties} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$duties};
		my $next_duty = $duties->[0]->{'timestamp'};
		my $jduties = encode_json $duties;
		&subs::db_update('appointments', { duties => $jduties, next_duty => $next_duty, server_time => &subs::rightNow() }, { app => $app, uuid => $uuid });
		&subs::appt_alarm_setter(&subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0]);
	}
	else {
		$file = &scan($c, $scandata);
	}


	&Websocket::send('server', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $uuid)});
	$c->render(json => { files => $file });
}

# A screenful of pictures, answered in one request.
#
# A music library or a photo grid asks for one picture per card. Every one of
# those used to be its own /file_open: the session check, the appointment read,
# the key walk and (on a phone) two prefork workers shared between them. A burst
# of covers could therefore hold the whole pool until the last image answered,
# and every other route - even a button press - queued behind it. This route does
# the shared work once and returns the pictures as data URIs.
#
# It deliberately serves only what it can answer without side effects. A picture
# that needs generating (no stored thumb), lives on a peer, or is not a plain
# /file_open comes back in `defer`; the client asks /file_open for those few
# through the existing single-flight and relay paths, at a small concurrency.
# The caller is an approved session, exactly as /file_open requires.
# POST /manager/thumbs
sub action_1360 {
	my $c = shift;
	my $payload = eval { $c->req->json } || {};
	$payload = {} unless ref $payload eq 'HASH';
	my $urls = $payload->{'urls'};
	unless (ref $urls eq 'ARRAY') {
		$urls = eval { decode_json($c->param('urls') // '') } || [];
	}
	$urls = [] unless ref $urls eq 'ARRAY';
	unless (($c->session('authentication') || '') eq 'approved'
		&& &authentication_passer($c) eq 'approved') {
		return $c->render(status => 403, json => { error => 'denied', items => {}, defer => [] });
	}
	# A batch is bounded in both items and bytes: it is one worker answering,
	# and a tablet should not have a 30 MB JSON body decoded in its browser.
	my $max_items = 80;
	my $max_bytes = 8 * 1024 * 1024;
	my $max_file  = 2 * 1024 * 1024;
	my %items;
	my @defer;
	my %appt_cache;
	my %secrets_cache;
	my %standard_cache;
	my $suds;
	my ($bytes, $count) = (0, 0);
	for my $i (0 .. $#$urls) {
		if ($count >= $max_items || $bytes >= $max_bytes) {
			push @defer, $i;
			next;
		}
		my ($src, $size) = &thumbs_bundle_one($c, $urls->[$i], \%appt_cache, \%secrets_cache, \%standard_cache, \$suds, $max_file);
		if (defined $src && length $src && $bytes + $size <= $max_bytes) {
			$items{$i} = $src;
			$bytes += $size;
			$count++;
		}
		else {
			push @defer, $i;
		}
	}
	# A batch is content, not a session answer: the pictures themselves keep the
	# long-lived cache header /file_open gives a thumb.
	$c->res->headers->cache_control('private, max-age=3600');
	$c->render(json => { items => \%items, defer => \@defer });
}

# POST /manager/appointment/writer
sub action_2946 {
	my $c = shift;
	my $parameters = $c->req->body_params->to_hash;
	my $movement = $parameters->{'type'} || $parameters->{'movement'} || '';
	unless (&peer_action_gate($c, &subs::peer_movement_action($movement))) {
		return $c->rendered(403);
	}
	my $peer = &peer_row_for_request($c);
	if ($peer && !&subs::peer_rate_ok($peer, 'action')) {
		return $c->rendered(429);
	}
	&appointment_writer($c,$parameters);
	$c->render(json => $parameters);
}

# GET /manager/home
sub action_3017 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $homepage = &homepage_maker($c);
	$homepage = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'home', contents => $homepage }, $timestamp);
	$c->render('text' => $homepage);
}

# GET /manager/register_grabber
sub action_3083 {
	my $c = shift;
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $returner = &register_grabber($app);
	$c->render(json => $returner);
}

# GET /manager/measures
sub action_3104 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	# the live rate snapshot fills the PV column without waiting for the half-hour
	eval { &subs::crypto_measures_sync(); };
	my $settings = &subs::settings_grabber({ app => 'measures' });
	my $measures = eval { return decode_json $settings->{'measures'} } || $gb::measures;
	if ( scalar keys %{$measures} == 0 ) { $measures = $gb::measures; }
	my $written = 0;
	foreach my $m ( keys %{$measures} ) {
		unless ($measures->{$m}->{'uuid'}) {
			$measures->{$m}->{'uuid'} = &subs::random_string_creator(25);
			delete $measures->{$m}->{'symbol'};
			$written = 1;
		}
	}
	if ($written == 1) {
		my $jmeasures = encode_json $measures;
		&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
	}
	my $contents = $c->render_to_string(
		template => '/measures/measures',
		timestamp => $timestamp,
		settings => $settings,
		measures => $measures
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'measures', contents => $contents }, $timestamp);

	$c->render(json => { window => $window });
}

# POST /manager/measures/assign
sub action_3134 {
	my $c = shift;
	my $mc_measure = $c->param('mc_measure');
	my $mc_app = $c->param('mc_app');
	my $ms_measure = $c->param('ms_measure');
	my $ms_uuid = $c->param('ms_uuid');
	my $ms_name = $c->param('ms_name');

	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) };
	foreach my $m ( grep { $_ eq $ms_measure } keys %{$measures} ) {
		if ($measures->{$m}->{'uuid'} eq $ms_uuid) {

			my $ameasure = eval { return decode_json &subs::setting_grabber({ app => $mc_app, setting => 'app_measures' }) };

			if ($ameasure->{$mc_measure}) {
				$measures->{$m}->{'app'} = &subs::unformat_name($mc_app);
				$measures->{$m}->{'app_measure'} = &subs::unformat_name($mc_measure);
				$measures->{$m}->{'pv'} = $ameasure->{$measures->{$m}->{'app_measure'}}->{'value'} if $ameasure->{$measures->{$m}->{'app_measure'}}->{'value'};
			}
		}
	}
	my $jmeasures = encode_json $measures;
	&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });

	$c->render(json => $measures);
}

# POST /manager/measures/edit
sub action_3160 {
	my $c = shift;
	my $measure = eval { return decode_json $c->param('measure') } || {};
	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) };
	foreach my $t ( qw/formulas types/ ) {
 		my @t = $measure->{$t} ? split ',', $measure->{$t} : ();

		$measure->{$t} = \@t;
	}
	if ($measure->{'m'}) {
		if ($measure->{'uuid'} eq 'new') {
			$measure->{'uuid'} = &subs::random_string_creator(26);
			until ( !$measures->{$measure->{'m'}} ) {
				$measure->{'m'} = '_' . $measure->{'m'};
			}
			$measures->{$measure->{'m'}} = $measure;
		} else {

		}

		my $jmeasures = encode_json $measures;
		&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
	}

	$c->render(json => $measure);
}

# POST /manager/measures/delete
sub action_3186 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) } || {};
	foreach my $m ( keys %{$measures} ) {
		if ($measures->{$m}->{'uuid'} eq $uuid) {
			delete $measures->{$m};
		}
	}

	my $jmeasures = encode_json $measures;
	&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
	$c->render(json => { measures => $measures });

}

# A process viewer for the machine (the Monitor app): CPU/memory graphs plus the
# process list, read through JawnOS::Platform::Process. The old start-menu htop
# figure came from `times` inside a prefork master that spent its life blocked
# in run(), so its numbers were nonsense; cumulative jiffies per pid plus a
# difference taken in the browser are correct no matter which prefork worker
# answers. On Termux the same reads work for JawnOS's own processes (shared UID);
# other apps' states are hidden and are simply skipped.
# GET /manager/process_monitor
sub action_4940 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $monitor_target = &process_monitor_remote_target();
	my $asked = $c->param('target');
	if (defined $asked && !ref $asked && length $asked) {
		$asked =~ s/^\s+|\s+$//g;
		if ($asked eq 'local') { $monitor_target = ''; }
		else {
			my $peer = &process_monitor_remote_peer($asked);
			$monitor_target = $peer ? ($peer->{'uuid'} || $asked) : $asked;
		}
	}
	my $view = (($c->param('view') // '') eq 'history') ? 'history' : '';
	my $history_device = $c->param('device');
	$history_device = '' unless defined $history_device && !ref $history_device;
	$history_device =~ s/^\s+|\s+$//g;
	$history_device = substr($history_device, 0, 255);
	my $contents = $c->render_to_string(
		template => 'monitor/monitor',
		timestamp => $timestamp,
		monitor_machines => &process_monitor_remote_machines(),
		monitor_target => $monitor_target,
		monitor_view => $view,
		monitor_history_device => $history_device
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'process_monitor', contents => $contents }, $timestamp);
	$c->render(json => { window => $window });
}

# POST /manager/process_monitor/remote_target
# Remember which machine the Monitor is watching. An empty target or `local`
# clears it; any other value has to name an active peer. The saved target is
# also the machine work will be outsourced to when this box is too busy.
sub action_4951 {
	my $c = shift;
	my $target = $c->param('target');
	$target = '' unless defined $target && !ref $target;
	$target =~ s/\A\s+|\s+\z//g;
	$target = '' if $target eq 'local';
	if (length $target && !&process_monitor_remote_peer($target)) {
		$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
		return;
	}
	&subs::setting_setter({ app => 'process_monitor', setting => 'remote_target', value => $target });
	$c->render(json => { ok => 1, target => $target });
}

# The machines Process Monitor may watch: every active peer but this one,
# deduped by uuid. Unlike Studio, the server is a valid target here: it has
# processes and load like any other box.
sub process_monitor_remote_machines {
	my $rows = &subs::remote_machine_lister({ self => 'no' }) || [];
	my $me = &subs::signatorial_designer();
	my (@out, %seen);
	foreach my $rm ( @{$rows} ) {
		next if (($rm->{'hostname'} || '') eq 'me' && ($rm->{'ip'} || '') eq '127.0.0.1');
		next if $me && (($rm->{'signatorial'} || '') eq $me);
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

# One active peer the Monitor can watch, re-checked before every relay so a
# target that went offline is not dialled.
sub process_monitor_remote_peer($uuid) {
	return unless defined $uuid && length $uuid && $uuid ne 'local';
	my $rows = &subs::remote_machine_lister({ self => 'no', connection => 'active' }) || [];
	my ($peer) = grep {
		(($_->{'uuid'} || '') eq $uuid || ($_->{'signatorial'} || '') eq $uuid)
			&& ($_->{'connection'} || '') eq 'active'
	} @{$rows};
	return $peer;
}

# The machine this Monitor last watched, remembered in its app settings.
sub process_monitor_remote_target {
	my $target = &subs::setting_grabber({ app => 'process_monitor', setting => 'remote_target' }) || '';
	$target = '' if $target eq 'local';
	return $target;
}

# GET /manager/process_monitor/data
sub action_4950 {
	my $c = shift;
	my $clk = 100;   # CLK_TCK

	# Watching another machine: a relayed copy is already at its target, so
	# this branch only answers a signed peer. Otherwise a chosen target is
	# proxied over the signed peer rail and never read as local data.
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	my $target = $c->param('target');
	$target = '' unless defined $target && !ref $target;
	$target =~ s/\A\s+|\s+\z//g;
	$target = '' if $target eq 'local';
	if ($remoted) {
		unless (&Manager::peer_action_gate($c, 'view')) {
			$c->render(json => { ok => 0, error => 'a relayed request must come from a linked machine' }, status => 403);
			return;
		}
	}
	elsif (length $target) {
		my $peer = &process_monitor_remote_peer($target);
		unless ($peer) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable', target => $target });
			return;
		}
		$c->param('remote_uuid' => $peer->{'uuid'});
		my $body = &Manager::remote_relay_request($c);
		my $data = eval { decode_json($body || '') };
		unless (ref $data eq 'HASH') {
			$c->render(json => { ok => 0, error => 'that machine did not answer', target => $target });
			return;
		}
		$c->render(json => $data);
		return;
	}

	# memory (KB)
	my $mem = JawnOS::Platform::Process::meminfo();
	my $mem_total = $mem->{'total'};
	my $mem_avail = $mem->{'available'};

	# uptime, to turn each pid's starttime into an age. Android denies the
	# uptime file to apps, so the age is simply unknown there (-1).
	my $uptime = JawnOS::Platform::Process::uptime();

	# per-core CPU: cumulative total and idle jiffies
	my $cpus = JawnOS::Platform::Process::cpu_times();

	my @procs;
	foreach my $row ( @{ JawnOS::Platform::Process::table() } ) {
		my $cmd = $row->{'cmdline'};
		$cmd =~ s/\s+$//;
		$cmd = $row->{'comm'} if $cmd eq '';
		$cmd = substr($cmd, 0, 90);
		my $age = -1;
		if (defined $uptime && defined $row->{'start'}) {
			$age = int($uptime - $row->{'start'} / $clk);
			$age = 0 if $age < 0;
		}
		push @procs, { p => $row->{'pid'}, pp => $row->{'ppid'}, t => ($row->{'utime'} + $row->{'stime'}), r => $row->{'rss'}, a => $age, n => $cmd };
	}
	# J priority numbers (parallel slice 9b): annotate every process with its
	# band, weight and touch-lease/decay state from the one shared policy
	# (JawnOS::Platform::Process through subs::process_jpn_annotate). The band
	# table travels in the payload so the Monitor's JavaScript never carries
	# its own copy of the numbers; touch leases come from the app setting the
	# UI/compositor/session reporter writes (app=process_monitor,
	# setting=jpn_touch_leases, JSON pid => lease_until_ms).
	my $jpn_lease_raw = &subs::setting_grabber({ app => 'process_monitor', setting => 'jpn_touch_leases' }) || '';
	my $jpn_leases = length $jpn_lease_raw ? eval { decode_json($jpn_lease_raw) } : {};
	$jpn_leases = {} unless ref $jpn_leases eq 'HASH';
	my $jpn_map = &subs::process_jpn_annotate(\@procs, { leases => $jpn_leases, now_ms => &subs::rightNow() });
	@procs = @{ $jpn_map->{'procs'} || [] };
	my $jpn_payload = {
		bands => $jpn_map->{'bands'} || [],
		touch_lease_ms => $jpn_map->{'touch_lease_ms'},
		decay_ms => $jpn_map->{'decay_ms'},
	};
	# The Monitor's headline: what this machine is running and how it is doing.
	# The battery comes through the shared sampler so a two-second poll does not
	# spawn termux-battery-status each tick; everything else is read here.
	my ($dbm, $database) = &subs::database_grabber();
	my $load = JawnOS::Platform::Process::loadavg();
	my $running_jobs = &subs::db_query('select count(*) as c from sync_jobs where state = ?', 'running')->hashes->[0]->{'c'} || 0;
	my $last_job = &subs::db_query('select note, updated from sync_jobs order by cast(updated as integer) desc limit 1')->hashes->[0] || {};
	my $active_peers = &subs::db_query('select count(*) as c from remote_machines where connection = ?', 'active')->hashes->[0]->{'c'} || 0;
	# Include the ./jawn master, which health_process_count leaves out: this is the
	# number a person reads as "how many processes jawn is running".
	my $jawn_procs = scalar grep { ($_->{'n'} || '') =~ m{(?:^|/)(?:jawn|President\.pl|Manager\.pl|Websocket\.pl|teletype\.pl|watch\.pl|Music\.pl|Alarm\.pl|pen\.pl)\b} } @procs;
	my $health = {
		version => &subs::jawn_version(),
		processes => $jawn_procs,
		load => $load,
		uptime => $uptime,
		database => {
			bytes => ($database && -e $database) ? (-s $database) : 0,
			wal_bytes => ($database && -e $database . '-wal') ? (-s $database . '-wal') : 0,
		},
		running_jobs => $running_jobs + 0,
		last_job => { note => $last_job->{'note'} || '', updated => $last_job->{'updated'} || '' },
		peers_active => $active_peers + 0,
		battery => &subs::battery_sample(),
		latency => (eval { &subs::webui_latency_summary({}) } || { ok => 0 }),
	};
	# Kernel reload status (hot reload H4): the build id and last reload result
	# from the record scripts/j_kernel_reload.pl --apply writes.
	$health->{'kernel'} = &subs::process_kernel_status();
	$c->render(json => { at => &subs::rightNow(), clk => $clk, mem_total => $mem_total, mem_avail => $mem_avail, cpus => $cpus, procs => \@procs, health => $health, jpn => $jpn_payload });
}

# GET /manager/warehouse
sub action_5391 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $settings = &subs::settings_grabber({ app => 'warehouse' });
	my $chosen = eval { return decode_json $settings->{'place'} } || ['all'];
	my $places = [ @{$chosen} ];
	# default the levels view to wherever we currently are; the moves ledger
	# reads the places the user actually picked, so it does not hide older stock
	unless (grep { $_ ne 'all' } @{$places}) {
		my $current = &subs::current_place();
		$places = [ $current ] if $current;
	}
	$settings->{'place'} = $places;
	my $warehouse = &warehouse_grabber({ places => $places });
	# the ledger's other face: Moves lists every move (stock and money), Levels
	# the current sums; the window opens on whichever the setting names
	my $moves = (($settings->{'display'} || 'levels') eq 'moves') ? &warehouse_moves({ places => [ grep { $_ ne 'all' } @{$chosen} ], limit => 300 }) : undef;
	my $contents = $c->render_to_string(
		template => 'warehouse/warehouse',
		timestamp => $timestamp,
		settings => $settings,
		warehouse => $warehouse,
		moves => $moves,
		search => ''
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'warehouse', contents => $contents }, $timestamp);
	$c->render(json => { window => $window });
}

# GET /manager/warehouse/listing
sub action_5419 {
	my $c = shift;
	my $search = &subs::unformat_name($c->param('search'));
	my $settings = &subs::settings_grabber({ app => 'warehouse' });
	my $places = eval { return decode_json $settings->{'place'} } || ['all'];
	# the ledger's other face: Levels is what is on hand now, Moves is every move
	# (stock and money) as it happened, signed
	if (($settings->{'display'} || 'levels') eq 'moves') {
		my @picked = grep { $_ ne 'all' } @{$places};
		my $moves = &warehouse_moves({ places => \@picked, search => $search, limit => 300 });
		my $html = $c->render_to_string(
			template => 'warehouse/moves',
			moves => $moves,
			search => $search || ''
		);
		$c->render(json => { html => $html, search => $search });
		return;
	}
	my $warehouse;
	if (defined $search && $search ne '') {
		$warehouse = &warehouse_grabber({ search => $search });
	}
	else {
		$warehouse = &warehouse_grabber({ places => $places });
	}
	my $html = $c->render_to_string(
		template => 'warehouse/listing',
		warehouse => $warehouse,
		places => $places,
		search => $search || ''
	);
	$c->render(json => { html => $html, search => $search });
}

# Add stock that arrived without a purchase: a gift, something found, or a
# transfer in. It is a stock row with no account, so it raises the shelf without
# touching the money ledger.
# POST /manager/warehouse/stock_in
sub action_5455 {
	my $c = shift;
	my $item = &subs::unformat_name($c->param('item'));
	my $place = $c->param('place');
	my $default_unit = &subs::setting_grabber({ app => $item, setting => 'unit' }) || 'each';
	my ($qty, $unit) = &subs::quantity_unit_split($c->param('quantity'), $default_unit, 1);
	my $reason = $c->param('reason') || 'gift';
	$reason = 'other' unless $reason =~ /^(?:gift|found|transfer|other)$/;
	return $c->render(json => { ok => 0, error => 'item' }) unless length $item;
	return $c->render(json => { ok => 0, error => 'place' }) unless defined $place && $place ne '';
	return $c->render(json => { ok => 0, error => 'unit' }) unless $gb::measures->{$unit};
	return $c->render(json => { ok => 0, error => 'quantity' }) unless $qty > 0;
	my $row = &subs::warehouse_movement({
		item => $item, quantity => $qty, unit => $unit, place => $place,
		timestamp => $c->param('timestamp') || &subs::rightNow(),
		type => 'stock_in', reason => $reason, source => 'warehouse',
	});
	$c->render(json => { ok => 1, uuid => $row->{'uuid'}, item => $item, quantity => $qty, unit => $unit });
}

# GET /manager/warehouse/journal
# One item's or one source document's journal, and - with a period (or from/to) -
# the day's arrivals instead: every positive movement in the window, so "what did
# I stock in today" reads the same table the shelf already keeps.
sub action_5474 {
	my $c = shift;
	my $item = &subs::unformat_name($c->param('item') // '');
	my $source_uuid = $c->param('source_uuid');
	my $period = lc($c->param('period') // '');
	$period =~ s/^\s+|\s+$//g;
	if (length $period || defined $c->param('from') || defined $c->param('to')) {
		my $now = &subs::rightNow();
		my ($start, $end, $label);
		if ($period eq '' || $period eq 'today' || $period eq 'day') {
			($start, $end) = &subs::period_bounds('day', $now);
			$label = 'today';
		}
		elsif ($period eq 'yesterday') {
			($start, $end) = &subs::period_bounds('day', $now - 86400000);
			$label = 'yesterday';
		}
		elsif ($period =~ /^(?:this[\s_]?week|week)$/) {
			($start, $end) = &subs::period_bounds('week', $now);
			$label = 'this week';
		}
		elsif ($period =~ /^last[\s_]?week$/) {
			my ($this) = &subs::period_bounds('week', $now);
			($start, $end) = &subs::period_bounds('week', $this - 1000);
			$label = 'last week';
		}
		elsif ($period =~ /^(?:this[\s_]?month|month)$/) {
			($start, $end) = &subs::period_bounds('month', $now);
			$label = 'this month';
		}
		elsif ($period =~ /^last[\s_]?month$/) {
			my ($this) = &subs::period_bounds('month', $now);
			($start, $end) = &subs::period_bounds('month', $this - 1000);
			$label = 'last month';
		}
		elsif ($period =~ /^(?:this[\s_]?year|year)$/) {
			($start, $end) = &subs::period_bounds('year', $now);
			$label = 'this year';
		}
		elsif ($period =~ /^last[\s_]?year$/) {
			my ($this) = &subs::period_bounds('year', $now);
			($start, $end) = &subs::period_bounds('year', $this - 1000);
			$label = 'last year';
		}
		else {
			my $read = sub {
				my ($value, $day_end) = @_;
				return undef unless defined $value && length $value;
				return $value + 0 if $value =~ /^\d+$/;
				my $epoch = eval { str2time($value) };
				return undef unless $epoch;
				return $epoch * 1000 + ($day_end ? 86400000 : 0);
			};
			$start = $read->($c->param('from'), 0);
			$end = $read->($c->param('to'), 1);
			$label = 'in that period';
		}
		return $c->render(json => { ok => 0, error => 'period', period => $period, count => 0, arrivals => [], rows => [] })
			unless defined $start && defined $end && $end > $start;
		my $q = &subs::db_query(
			'select item, quantity, unit, place, type, timestamp, data from warehouse'
				. ' where cast(timestamp as integer) >= ? and cast(timestamp as integer) < ?'
				. ' and cast(quantity as real) > 0 order by cast(timestamp as integer) asc limit 500',
			$start, $end
		);
		my @rows = $q ? @{ $q->hashes } : ();
		my @arrivals;
		foreach my $r ( @rows ) {
			next unless ref $r eq 'HASH';
			my $data = eval { decode_json($r->{'data'} || '') } || {};
			push @arrivals, {
				item => $r->{'item'} // '',
				quantity => 0 + ($r->{'quantity'} // 0),
				unit => $r->{'unit'} // '',
				place => $r->{'place'} // '',
				type => $r->{'type'} // '',
				reason => $data->{'reason'} // '',
				timestamp => $r->{'timestamp'} // '',
				when => eval { &subs::clock_zone_text($r->{'timestamp'}, undef, '%a %b %d %Y, %I:%M%P') } || '',
			};
		}
		return $c->render(json => {
			ok => 1, period => $label, from => $start, to => $end,
			item => '', count => scalar @arrivals, arrivals => \@arrivals, rows => \@rows,
		});
	}
	my ($q,$rows);
	if ($source_uuid) {
		# movements caused by a particular document (transaction/invoice)
		$item = '';
		$q = &subs::db_query('select * from warehouse where app_uuid=? order by timestamp desc limit 200', $source_uuid);
	}
	else {
		$q = &subs::db_query('select * from warehouse where item=? order by timestamp desc limit 200', $item);
	}
	$rows = $q ? $q->hashes : [];
	foreach my $r ( @{$rows} ) {
		$r->{'journal'} = eval { return decode_json $r->{'data'} } || {};
	}
	my $html = $c->render_to_string(
		template => 'warehouse/journal',
		item => $item,
		rows => $rows
	);
	$c->render(json => { html => $html, item => $item, count => scalar @{$rows} });
}

# What an item has on hand right now - what the warehouse Levels view shows, but
# readable by a page or an agent that is reasoning about buying more. Its
# packaging rides along, so a low figure can name the package that would cover
# it (a six-pack when two are left and the shop comes once a week).
# GET /manager/warehouse/on_hand
sub action_5502 {
	my $c = shift;
	my $item = &subs::unformat_name($c->param('item'));
	my $stock = &subs::warehouse_stock_for($item);
	my $packaging = eval { return decode_json &subs::setting_grabber({ app => $item, setting => 'app_packaging' }) }
		|| eval { return decode_json &subs::setting_grabber({ app => $item, setting => 'packaging' }) }
		|| {};
	# a target turns the reading into a restock plan (how much of which pack to buy)
	my $target = $c->param('target');
	my $restock = (defined $target && $target =~ /[0-9]/) ? &subs::warehouse_restock_for($item, $target + 0) : undef;
	$c->render(json => { item => $item, on_hand => $stock, packaging => $packaging, restock => $restock });
}

# GET /manager/warehouse/low
# Every item the house draws whose Days left is inside its Low stock days - the
# all-items answer to "what is running low?" the shelf's own reading, so the
# sweep, the spoken answer and the Market's due test share one rule.
sub action_5503 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	$timestamp = undef unless defined $timestamp && $timestamp =~ /^\d+$/;
	$c->render(json => &subs::warehouse_low_stock($timestamp));
}

# GET /manager/warehouse/moves
# One item's movement history as JSON, so a spoken "where did the coffee go?"
# can say what changed and when without reading the journal's HTML. It reads
# the same signed moves ledger the warehouse window draws.
sub action_5504 {
	my $c = shift;
	my $item = &subs::unformat_name($c->param('item'));
	return $c->render(json => { ok => 0, error => 'item', item => '' }) unless length $item;
	my $limit = $c->param('limit');
	$limit = 20 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	$limit = 100 if $limit > 100;
	my $ledger = &warehouse_moves({ search => $item, limit => $limit }) || [];
	my @moves;
	foreach my $m ( @{$ledger} ) {
		next unless ref $m eq 'HASH' && ($m->{'item'} // '') eq $item;
		push @moves, {
			%{$m},
			when => eval { &subs::clock_zone_text($m->{'timestamp'}, undef, '%a %b %d %Y, %I:%M%P') } || '',
		};
		last if scalar @moves >= $limit;
	}
	$c->render(json => { ok => 1, item => $item, count => scalar @moves, moves => \@moves });
}

# GET /manager/warehouse/purchases
# What was bought at one vendor in a period, read from the money ledger the
# warehouse already keeps (kind='money', type='transaction', movement='expense').
# The item is often blank on an imported receipt, so items are listed only when
# a row has one; the total and count always speak.
sub action_5505 {
	my $c = shift;
	my $vendor = &subs::unformat_name($c->param('vendor'));
	return $c->render(json => { ok => 0, error => 'vendor', count => 0, total => 0, items => [] })
		unless length $vendor;
	my $period = $c->param('period') || 'month';
	my $now = &subs::rightNow();
	my ($from, $to, $label);
	if ($period eq 'last_month') {
		my ($this) = &subs::period_bounds('month', $now);
		($from, $to) = &subs::period_bounds('month', $this - 1000);
		$label = 'last month';
	}
	elsif ($period eq 'last_week') {
		my ($this) = &subs::period_bounds('week', $now);
		($from, $to) = &subs::period_bounds('week', $this - 1000);
		$label = 'last week';
	}
	elsif ($period eq 'last_year') {
		my ($this) = &subs::period_bounds('year', $now);
		($from, $to) = &subs::period_bounds('year', $this - 1000);
		$label = 'last year';
	}
	elsif ($period eq 'yesterday') {
		($from, $to) = &subs::period_bounds('day', $now - 86400000);
		$label = 'yesterday';
	}
	else {
		my %unit = (day => 'day', week => 'week', month => 'month', year => 'year');
		my $u = $unit{$period} || 'month';
		($from, $to) = &subs::period_bounds($u, $now);
		$label = $u eq 'day' ? 'today' : 'this ' . $u;
	}
	my $like = '%' . join('%', split /\s+/, $vendor) . '%';
	my $rows = &subs::db_query(
		"select vendor, item, total, timestamp from warehouse where kind='money' and type='transaction' and movement='expense' and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) < cast(? as integer) and lower(vendor) like ? order by cast(timestamp as integer) desc",
		$from, $to, $like
	)->hashes || [];
	my ($count, $total) = (0, 0);
	my (%seen, @items);
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		$count++;
		$total += abs(($r->{'total'} || 0) + 0);
		my $item = $r->{'item'} // '';
		$item =~ s/^\s+|\s+$//g;
		push @items, $item if length $item && !$seen{lc $item}++ && @items < 8;
	}
	$c->render(json => {
		ok => 1, vendor => &subs::format_name($vendor), period => $label,
		count => $count, total => $total, items => \@items,
	});
}

# GET /manager/editor
sub action_7071 {
	my $c = shift;
	my $editor = &editor_maker($c);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'editor', contents => $editor }, $c->param('timestamp'));
	$c->render(text => $website);
}

# GET /manager/app_section
#
# The parts an appointment window carries but does not show - the details
# (transaction) panel, the app's measures, and the bottom line's shelf and period
# readings - used to be rendered into every open and left hidden, which was 11 KB
# of the 42 KB a window costs for a form nobody had asked to see. They are fetched
# here the first time a control shows them. The details form and the measures are
# read the same way the window reads them, markers and all, so the form is the one
# the window would have drawn; the readings need only the app's own numbers.
sub action_18101 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $section = $c->param('section') || '';
	return $c->render(text => '', status => 400) unless length $app && $section =~ /^(?:details|measures|stats)$/;
	return $c->render(text => '', status => 403) if &subs::app_hidden_now($app);
	my $html;
	if ($section eq 'stats') {
		# the readings do not need the window's appointment set: one pass over
		# the app's rows and its shelf builds every period the header asked for
		my $app_stats = &subs::appointment_statistics_for($app);
		$html = $c->render_to_string(template => 'apps/appointment_stats', app_stats => $app_stats, app => $app);
	}
	else {
		my $appts = &log_reader({ app => $app, view => 'centre_view' });
		return $c->render(text => '') unless $appts->{$app};
		my $markers = (ref $appts->{'__specs'} eq 'HASH') ? ($appts->{'__specs'}->{'markers'} || '') : '';
		&appts_marker_builder($appts) if $markers ne 'yes';
		$appts->{$app}->{'setting'}->{'app_measures'} = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
		if ($section eq 'details') {
			$html = $c->render_to_string(template => 'apps/app_details', appts => $appts, a => $app, app => {});
		}
		else {
			$html = $c->render_to_string(template => 'apps/app_measures', appts => $appts, settings => $appts->{$app}->{'setting'}, a => $app);
		}
	}
	$c->render(text => $html);
}

# GET /manager/magazine/neighbour_publish
sub action_7077 {
	my $c = shift;
	my $ip = $c->param('ip');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $remote_machine = &subs::db_select('remote_machines', undef, { uuid => $uuid, ip => $ip })->hashes->[0];
	$remote_machine = &remote_useragent_maker({ signatorial => $remote_machine->{'signatorial'}, rm => $remote_machine });
	if ($remote_machine->{'ua'}) {
		my ($db,$database,$sql) = &subs::database_grabber();
		my $q = &subs::db_query('select * from magazine where status = ?', 'publish');
		my $articles = $q->hashes;
		my $json = encode_json $articles;

		my $npq = &subs::db_query('select title,uuid from magazine where status != ?', 'publish');
		my $nparticles = $npq->hashes;
		my $npjson = encode_json $nparticles;

		my $port_quest = &subs::db_query('select * from remote_machines where ip=?', $ip);
		my $ports = $port_quest->hashes;
		my $remote = $ports->[-1];
		my $port = $remote->{'port'};
		my $string = '/manager/magazine/publishing_receive';
		my $remote_params = { articles => $json, nonpublished => $npjson };
		my $res = eval { return $remote_machine->{'ua'}->post('https://' . $ip . ':' . $port . $string => form => $remote_params)->result };
		if ($res) {
			$c->render('text' => $res->body);
		}
		else { $c->render('text' => 'no good'); }

	}
	else {
		$c->render('text' => 'no idea');
	}
}


# GET /manager/measures/answer
#
# One measure question answered as JSON: the newest reading of a named measure,
# the readings totalled over a period, or the step goal read at a named day. The
# spoken life resolver calls the same helpers, so the answer a watch hears and
# the answer this route returns cannot drift.
sub action_58312 {
	my $c = shift;
	$c->render(json => &subs::life_measure_answer(
		$c->param('mode') // 'reading',
		$c->param('measure') // '',
		$c->param('period') // 'week',
		$c->param('date'),
	));
}

# GET /manager/appointments/freebusy
#
# Whether a window holds a calendar event: start and end in epoch milliseconds,
# the same appointment types the agenda draws. A session that runs into the
# window counts by the time it actually overlaps.
sub action_58313 {
	my $c = shift;
	$c->render(json => &subs::life_free_busy(
		$c->param('start'),
		$c->param('end'),
		{ chip_id => &subs::device_setter() },
	));
}

# POST /manager/appointment/reminder_repeat
#
# A repeating reminder is one rule, one Clock notification row. The words to
# remember and the recurrence ("every sunday") are resolved from the words into
# the moments they name, in local time, and the row re-arms itself at each one
# until its horizon. No appointment and no derived alarm are written here; the
# notice starts its app (if any) only when it fires.
sub action_58314 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') || 'reminders');
	$app = 'reminders' unless length $app;
	my $text = $c->param('text') // '';
	$text =~ s/^\s+|\s+$//g;
	my $schedule = $c->param('schedule') // '';
	$schedule =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => &subs::ui('I need what to remind you about.') })
		unless length $text;
	return $c->render(json => { ok => 0, error => &subs::ui('I need how often to remind you.') })
		unless length $schedule;
	my $now = &subs::rightNow();
	# A caller may name the first moment outright. With only an hour and a
	# minute, the first occurrence in local time is used, the same way the alarm
	# form reads them; a spring-forward day still resolves to the next real time.
	my $start = $c->param('start');
	if (defined $start && "$start" =~ /^\d{12,}$/ && $start > 0) {
		$start = int($start);
	}
	else {
		my $hour = $c->param('hour');
		my $minute = $c->param('minute');
		if (defined $hour && $hour =~ /^\d{1,2}$/ && defined $minute && $minute =~ /^\d{1,2}$/) {
			$hour = 23 if $hour > 23;
			$minute = 59 if $minute > 59;
			my @lt = localtime(int($now / 1000));
			my $ts = timelocal(0, int($minute), int($hour), $lt[3], $lt[4], $lt[5]);
			$ts += 86400 while $ts * 1000 <= $now;
			$start = $ts * 1000;
		}
		else {
			$start = $now;
		}
	}
	my $until = $c->param('until');
	# A horizon may arrive as words ("for the next 2 months", "until June")
	# from a model or a form, or as an epoch from a caller that resolved one.
	# Fold the words into the schedule so both shapes reach the same parser.
	if (defined $until && length $until && "$until" !~ /^\d+$/) {
		my $extra = $until;
		$extra =~ s/^\s+|\s+$//g;
		$schedule .= ($extra =~ /^(?:for|until|through)\b/i ? ' ' : ' until ') . $extra if length $extra;
		$until = 0;
	}
	$until = (defined $until && "$until" =~ /^\d+$/) ? int($until) : 0;
	my $plan = eval { &subs::schedule_from_text($schedule, $start, app => $app, type => 'start', max => 400, default_until => $until) } || {};
	return $c->render(json => { ok => 0, error => ($plan->{'ask'} || &subs::ui('I could not read that recurrence.')) })
		if $plan->{'ask'};
	# One rule, one row: the first moment plus every date the recurrence names,
	# sorted and deduped. The normalizer keeps a thousand at most.
	my (@dates, %seen);
	foreach my $ts ($start, @{ ref $plan->{'dates'} eq 'ARRAY' ? $plan->{'dates'} : [] }) {
		next unless defined $ts && !ref $ts && "$ts" =~ /^\d{12,}$/;
		next if $seen{$ts}++;
		push @dates, int($ts);
	}
	@dates = sort { $a <=> $b } @dates;
	$until = $plan->{'until'} || $until || 0;
	$until = int($until) if "$until" =~ /^\d+$/;
	my @existing = @{ &subs::clock_notifications_read() };
	my $running = scalar grep { ($_->{'state'} || '') eq 'running' } @existing;
	return $c->render(json => { ok => 0, error => 'full' }) if $running >= 10;
	# Turn the words a person typed into signatorials, exactly as the timer
	# route does: 'all' is the whole house, 'me' this machine, and anything else
	# is matched against the clock's labels or the peer rail's name resolver.
	my $resolve_machines = sub {
		my ($raw) = @_;
		return [] unless defined $raw && length "$raw";
		my @words = grep { length } split /[,;]+/, "$raw";
		return [] unless @words;
		my $self = &subs::signatorial_designer() || '';
		my $known = eval { &subs::clock_machines() } || [];
		my (@out, %seen);
		foreach my $word (@words) {
			my $w = lc $word;
			$w =~ s/^\s+|\s+$//g;
			next unless length $w;
			if ($w =~ /^(?:all|every|everyone|house)$/) {
				$w = 'all';
			}
			elsif ($w eq 'me' || $w eq 'this machine') {
				$w = $self;
			}
			else {
				my $bare = $w;
				$bare =~ s/^(?:the|my|a|an)\s+//;
				my $hit = '';
				foreach my $m (@{ $known }) {
					next unless ref $m eq 'HASH';
					my $value = $m->{'value'} || '';
					next unless length $value;
					my $label = lc($m->{'label'} || '');
					$label =~ s/^\s+|\s+$//g;
					my $label_bare = $label;
					$label_bare =~ s/^(?:the|my|a|an)\s+//;
					if ($w eq lc($value) || $w eq $label || $bare eq lc($value) || $bare eq $label_bare) {
						$hit = $value;
						last;
					}
				}
				unless (length $hit) {
					my $uuid = eval { &remote_machine_by_words($bare) } || '';
					if (length $uuid) {
						my $rm = eval { &subs::db_select('remote_machines', undef, { uuid => $uuid })->hash } || {};
						$hit = $rm->{'signatorial'} || '';
					}
				}
				$w = $hit;
			}
			next unless length $w;
			next if $seen{$w}++;
			push @out, $w;
		}
		return \@out;
	};
	my $silent = $c->param('silent') ? 1 : 0;
	my $chime = defined $c->param('chime') ? (($c->param('chime') && $c->param('chime') ne '0' && $c->param('chime') ne 'off') ? 1 : 0) : 1;
	my $speak = defined $c->param('speak') ? (($c->param('speak') && $c->param('speak') ne '0' && $c->param('speak') ne 'off') ? 1 : 0) : 1;
	my $seconds = int(($start - $now + 999) / 1000);
	$seconds = 1 if $seconds < 1;
	my $uuid = &subs::random_string_creator(24);
	my $timer = &subs::clock_normalize_timer({
		uuid => $uuid,
		label => $text,
		seconds => $seconds,
		started_at => $now,
		ends_at => $start,
		state => 'running',
		app => $app,
		sound => &subs::clock_valid_timer_sound($c->param('sound')),
		volume => 70,
		silent => $silent,
		chime => $chime,
		speak => $speak,
		kind => 'notification',
		machines => $resolve_machines->($c->param('machines')),
		repeat => { dates => \@dates, until => $until },
		created => $now,
	});
	push @existing, $timer;
	&subs::clock_notifications_write(\@existing);
	&subs::clock_poke($now);
	&subs::clock_send_console(&Websocket::console_command('jawnosClockRefresh'));
	$c->render(json => {
		ok => 1, app => $app, count => scalar @dates, first => $start, until => $until, id => $uuid,
	});
}

# A folder of videos is one montage sheet: this route answers the row's pending
# tiles with the cached layout, starts the one bounded job that makes the sheet
# on a miss, and (with format=png) serves the PNG those tiles point at. The
# folder is the only thing the client names, and it must be a media path this
# house may read.
sub action_58318 {
	my $c = shift;
	my $folder = $c->param('folder') // '';
	$folder =~ s{/+$}{} unless $folder eq '/';
	unless (length $folder && -d $folder && &subs::media_path_allowed($folder)) {
		return $c->render(status => 400, json => {
			ready => 0, error => 'that folder is not a readable media folder',
		});
	}
	# The same private-app rule /file_open applies to a poster: a sheet covers
	# every video in the folder, so it is not served outside a private place or
	# without the fingerprint grant.
	my $private_owner = &folders_owning_app($folder);
	if (length($private_owner // '') && &subs::app_private_now($private_owner)
		&& (!&subs::private_reachable_now() || !&media_grant_open($c))) {
		return $c->render(status => 403, json => { ready => 0, error => 'private' });
	}
	if (lc($c->param('format') // '') eq 'png') {
		my $cached = &music_montage_manifest_read($folder);
		my $names = &music_montage_video_names($folder, 1);
		my $sig = &music_montage_signature($folder, $names);
		my $png = "$folder/.thumbs/.montage.png";
		my @st = stat($png);
		# serve only a sheet whose manifest still describes this folder: a
		# replaced poster makes the old sheet stale, so the next view rebuilds
		if ($cached && ($cached->{'sig'} // '') eq $sig && @st && $st[7] > 0) {
			$c->res->headers->content_type('image/png');
			$c->res->headers->cache_control('private, max-age=600');
			$c->reply->file($png);
			return;
		}
		&music_montage_spawn($folder);
		&thumb_placeholder($c);
		return;
	}
	$c->render(json => &music_montage_status($folder));
}

1;
