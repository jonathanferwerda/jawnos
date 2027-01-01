package Manager;

# Manager helpers, part 14 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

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

sub manager_reset($c) {

	# A relayed copy is another machine's press, already judged by its own
	# gallery_appts setting: this machine mirrors it whatever its own device-class
	# row says (a phone's mobile row is off while the house row is on, and that
	# used to drop every relayed play, stop and played mark).
	my $gallery_relayed = (($c->param('remoted') // '') eq 'yes'
		|| ($c->param('dissemination') // '') eq 'yes'
		|| ($c->param('relay_id') // '') ne ''
		|| ($c->param('source_signatorial') // '') ne '') ? 1 : 0;
	if (!$gallery_relayed && ($c->param('account') eq 'gallery' && &subs::setting_grabber({ app => 'me', setting => 'gallery_appts' }) eq 'off' )) {
		return { 'cv' => 'inapplicable' };
	}
	my $timestamp = &timestamp_adjuster($c);

	my $app = &subs::unformat_name($c->param('app'));
#	&subs::cache_delete({ app => $app, context => 'template' });
	my $browser_tab_id = $c->param('browser_tab_id');
	my $locking_status = $c->param('lockingStatus');
	my $server_time = $c->param('server_time') || &subs::rightNow() || $timestamp;
	$c->param('server_time' => $server_time);
	my $type = $c->param('type');
	# A day is written in the appointment it was pressed in: its band wears
	# that appointment's name, not a separately typed event.
	# A remote-helpdesk session is a regular start with subtype=desktop: it runs
	# the whole start/stop logic (toggle, automation, defaults, stock, duration)
	# and is told apart only by its subtype. Only the one subtype this build writes
	# is accepted, so a stray parameter cannot label an arbitrary press.
	my $subtype = (($c->param('subtype') // '') eq 'desktop') ? 'desktop' : '';

	# A command carries the press's id from the watch/deck; a second copy (the
	# direct relay and the queued one, or two machines draining the queue) must
	# not run it again or write a second row. The cache is local.
	my $command_id = $c->param('command_id') || '';
	if ($command_id && (($type || '') eq 'command' || ($type || '') eq 'kill')) {
		if (&subs::command_already_applied($command_id)) {
			return { app => $app, cv => 'duplicate', command_id => $command_id };
		}
		&subs::command_mark_applied($command_id);
	}
	# the type the request named, before the branches below rewrite $type: a
	# start/stop moves which appointment owns the desktop theme, and the push at
	# the foot of this sub repaints every open manager at once
	my $theme_movement = $type || '';
	# The Add press reads the redrawn window out of the reply (`cv`); a start or
	# stop does not, and only needs its header at once. The header is rendered
	# inline for every press - see appt_header_printer for why it must not be
	# forked - and $wants_cv only decides whether the window is drawn here too.
	my $wants_cv = ($c->param('cv') // '') eq 'yes' ? 1 : 0;
	my $seg_t0 = &subs::rightNow();
	my @seg_times;
	my $seg = sub { my $now = &subs::rightNow(); push @seg_times, ($_[0] . '=' . ($now - $seg_t0)); $seg_t0 = $now; };
#	($app,undef,$type) = &subs::typesetter($app);
	$type = $type || $c->param('type');
	my $init = &subs::setting_initializer($app,$timestamp);
	$app = $init->{'app'};
	$seg->('init');
	$c->param('app' => $app);
	# A stop names the session it closes: managerReset sends the open session's uuid
	# (read off the appointment header), so the same stop closes that same row on
	# every machine instead of each resolving "the open session" against its own -
	# possibly different - copy of the database. A start still mints its own uuid
	# and carries it through the relay below.
	my $target_uuid = $c->param('uuid') || '';
	my $uuid = $c->param('uuid') || &subs::random_string_creator(40);
	$c->param('uuid' => $uuid);
	my $resume_source_uuid;
	# A resume reopens the row its last stop/cancel left. Resolve that row now,
	# before the relay, the way a stop names the session it closes: every machine
	# then reopens one and the same row instead of each reading "the newest
	# stop" from its own - possibly different - copy of the database. Only a
	# session that had already started at the press can be the one it reopens, so
	# the newest start is bounded by the press timestamp, as a stop's fallback is.
	if ($type eq 'resume' && !$target_uuid) {
		my $resume_at = $timestamp || &subs::rightNow();
		my $last = &subs::db_query('select uuid, source_uuid from appointments where app = ? and (type = ? or type = ?) and timestamp <= ? order by timestamp DESC LIMIT 1', $app, 'stop','cancel', $resume_at)->hashes->[0];
		if ($last && $last->{'uuid'}) {
			$target_uuid = $last->{'uuid'};
			$uuid = $target_uuid;
			$c->param('uuid' => $uuid);
			$resume_source_uuid = $last->{'source_uuid'};
		}
	}
	# A stop names one row before it is relayed, resolved here on the machine
	# that received the press. Relaying the client's name unchanged was not enough:
	# when that name is one header behind (a session already closed) or a session
	# begun after a backdated press, each peer resolved the fallback against its
	# own copy and one press closed two same-name sessions, one per machine. Resolve
	# once here, whatever the client sent, and travel with that uuid. A press that
	# closes nothing travels with a uuid no row holds, so a peer's lagging copy
	# cannot sweep up a different open session either.
	if ($type eq 'stop') {
		my $resolved = &subs::stop_target_row($app, $target_uuid, $timestamp);
		$target_uuid = ($resolved && $resolved->{'uuid'}) ? $resolved->{'uuid'} : &subs::random_string_creator(40);
		$uuid = $target_uuid;
		$c->param('uuid' => $uuid);
	}
	# A session that was an option or model of a parent that has already ended
	# resumes on its own: the parent's stop must not close it again on the next
	# merge. Decide it here, on the machine that received the press, and relay the
	# answer so every peer detaches the same row instead of each reading its own -
	# possibly lagging - copy of the parent. A caller that named a uuid is
	# answered from that row.
	if ($type eq 'resume') {
		if (!defined $resume_source_uuid && $target_uuid) {
			my $linked = &subs::db_query('select source_uuid from appointments where uuid = ? limit 1', $target_uuid)->hash;
			$resume_source_uuid = $linked ? $linked->{'source_uuid'} : undef;
		}
		$c->param('detach_source' => &subs::source_parent_ended($resume_source_uuid) ? 'yes' : 'no')
			if defined $resume_source_uuid;
	}
	my $returner = { app => $app, timestamp => $timestamp, server_time => $server_time, init => $init, uuid => $uuid };
	# A gallery_appts appointment (account gallery: a music play) is sent to the
	# peers through the relay utility, not left for the next remote_sync pass. The
	# priority key makes an absent or failed peer hold the change on the queue.
	# The played announcement below belongs to the same row, so its early return
	# relays too.
	my $gallery_appt = (($c->param('account') // '') eq 'gallery') ? 1 : 0;
	my $relay_params = { dissemination => 'yes' };
	$relay_params->{'relay_key'} = '__president/gallery_appts' if $gallery_appt;
	# A music play that passes the house's floor announces itself while it is
	# still running, so the appointment counts from that moment instead of
	# waiting for a stop a short skip never sends. The server is the judge: it
	# recomputes the floor from the readings this post carries (ten seconds
	# watched or ten percent of the file, whichever is lower) and writes played
	# only when they clear it, so the client's claim is a hint, not the truth.
	# Watched time is the measure, never the file position: a resume or seek
	# near the end watched almost nothing. The row itself is never dropped for
	# being short here - only not counted; the stop below tombstones it.
	if ((($type // '') eq 'played') && ($c->param('account') // '') eq 'gallery') {
		my $play_uuid = $target_uuid;
		my $play_row = ($play_uuid)
			? &subs::db_query('select uuid, app, data from appointments where uuid = ? and app = ? limit 1', $play_uuid, $app)->hash
			: &subs::stop_target_row($app, undef, $timestamp);
		my $played = 0;
		if ($play_row && $play_row->{'uuid'}) {
			my $play_pos = $c->param('pos_s');
			my $play_watched = $c->param('watched_s');
			$play_watched = (defined $play_pos && $play_pos =~ /\A-?\d+(?:\.\d+)?\z/) ? $play_pos : undef
				unless defined $play_watched && $play_watched =~ /\A-?\d+(?:\.\d+)?\z/;
			my $play_dur = $c->param('dur_s');
			if ((defined $play_watched && $play_watched =~ /\A-?\d+(?:\.\d+)?\z/)
				&& (defined $play_dur && $play_dur =~ /\A-?\d+(?:\.\d+)?\z/) && $play_dur > 0) {
				my $need = 0.10 * $play_dur;
				$need = 10 if $need > 10;
				if ($play_watched >= $need) {
					my $play_data = eval { (defined $play_row->{'data'} && length $play_row->{'data'}) ? decode_json($play_row->{'data'}) : {} };
					if (!$@ && ref $play_data eq 'HASH') {
						$play_data->{'pos_s'} = $play_pos + 0 if defined $play_pos && $play_pos =~ /\A-?\d+(?:\.\d+)?\z/;
						$play_data->{'watched_s'} = $play_watched + 0;
						$play_data->{'dur_s'} = $play_dur + 0;
						$play_data->{'played'} = 1;
						$play_data->{'played_s'} = $play_watched + 0;
						my $play_json = eval { encode_json($play_data) };
						if (defined $play_json && length $play_json) {
							&subs::db_update('appointments', { data => $play_json, server_time => $server_time }, { uuid => $play_row->{'uuid'}, app => $app });
							$played = 1;
						}
					}
				}
			}
			$returner->{'uuid'} = $play_row->{'uuid'};
		}
		$returner->{'played'} = $played;
		&subs::subprocessor(sub {
		  Mojo::IOLoop->reset;
			&remote_relay_request($c, $relay_params);
		}, { name => 'reset remote relay' });
		return $returner;
	}
	# A media press names the machine that does the work (the camera, scan and
	# record dropdowns carry its signatorial). The request is relayed to that
	# machine, which reads its own signatorial back and captures; this one only
	# writes the row. Without the guard both ends capture - the duplicate
	# pictures the old "any camera in the house" path produced.
	my $capture_machine = $c->param('remote_signatorial') || '';
	my $capture_here = ($capture_machine eq '' || $capture_machine eq &subs::signatorial_designer()) ? 1 : 0;
	my $source = $c->param('source');
	my $account = $c->param('account');
	# A media play that resumes soon after a stop is the same viewing, not a new
	# one: a player that glitched, a page reloaded by a version bump, or a track
	# picked again within the window continues the row it left instead of
	# writing a second appointment. The gap is recorded as a pause, so the row's
	# length still says how much was watched. The window matches the house's
	# other short-gap resumes (the internet site tick and games use five minutes).
	my $music_resume_gap = 0;
	my $music_open_twin;
	if ((($source // '') eq 'music')
		&& (($type // '') eq 'start' || ($type // '') eq 'record')
		&& !$target_uuid && !$c->param('subtype')) {
		my $window = 5 * 60 * 1000;
		my $at = $timestamp || &subs::rightNow();
		my $last = eval {
			return &subs::db_query('select uuid, type, timestamp, stop_timestamp, stop_seen from appointments where app = ? and source = ? and type in (?, ?) order by cast(timestamp as integer) DESC LIMIT 1', $app, 'music', 'start', 'stop')->hashes->[0];
		};
		if ($last && $last->{'uuid'}) {
			my $opened = (($last->{'type'} // '') ne 'stop')
				&& !(defined $last->{'stop_seen'} && length $last->{'stop_seen'});
			if ($opened) {
				# A player that reloaded never wrote its stop; the row is still
				# open, so the next play simply adopts it.
				$music_open_twin = $last;
			}
			elsif (defined $last->{'stop_timestamp'} && length $last->{'stop_timestamp'}
				&& $last->{'stop_timestamp'} =~ /^\d+$/) {
				my $gap = $at - (0 + $last->{'stop_timestamp'});
				if ($gap >= 0 && $gap <= $window) {
					$music_resume_gap = $gap;
					$type = 'resume';
					$target_uuid = $uuid = $last->{'uuid'};
					$c->param('uuid' => $uuid);
				}
			}
		}
	}
	# What this request writes is the person's own step: a press on the rail or on
	# a window's button. db_insert stamps each row with this, so the clothesline
	# can tell the person's steps from a task's checkbox or a default option.
	$subs::appointment_source = (defined $source && length $source) ? $source : 'press';
	my $measure_is_open = $c->param('measure_is_open');
	my $usual_duration = $init->{'duration'};
	if ($locking_status eq 'on') {
		$c->param('duration', $usual_duration)
	}
	my ($appt_header, $header_appts);
	$relay_params->{'detach_source'} = $c->param('detach_source') // '' if $type eq 'resume';
	&subs::subprocessor(sub {
	  Mojo::IOLoop->reset;
		&remote_relay_request($c, $relay_params);
	}, { name => 'reset remote relay' });
	my $duration = &duration_read($c->param('duration'));
	# A value the person typed but the reader could not parse falls back to the
	# app's usual length for a start; it must not pass that fallback off as a typed
	# stop length or schedule a stop nobody named.
	my $duration_readable = defined $duration ? 1 : 0;
	$duration = &duration_read($usual_duration) unless defined $duration;
	$duration = 0 unless defined $duration;
	$c->param('uuid' => $uuid);
	#&subs::setting_setter({ app => $app, setting => 'duration', value => $c->param('duration'), timestamp => $timestamp }) unless $usual_duration;

	my $unit = $c->param('unit');

	my $quantity = $c->param('quantity');
	if (defined $quantity && $quantity =~ /[a-zA-Z]/) {
		# a hybrid quantity carries its own unit ("355 mL", "355ml"); the shared
		# splitter canonicalises the case, so a typed unit reaches the warehouse as
		# the measure it names instead of the app's default
		my ($typed_quantity, $typed_unit) = &subs::quantity_unit_split($quantity);
		$quantity = $typed_quantity;
		$unit = $typed_unit if defined $typed_unit && length $typed_unit;
	}

	my $manufacturer = $c->param('manufacturer');
	my $project = $c->param('project');
	my $camera = $c->param('camera') || 0;
	my $feed = $c->param('feed');
	my $notes = $c->param('notes');
	$notes =~ s/\$/\\\$/gi;
	my $digits = $c->param('digits');
	my $mirror = $c->param('mirror');
	my $file = $c->param('file');
	# A press that reopens or re-times an existing session (resume, pause,
	# delay) writes that row in place, and the browser sends no `file` with it.
	# Carrying the absent parameter into the update set the column to NULL and
	# dropped the files already attached to the session, so only a caller that
	# really sends a file list may replace it.
	my $file_update = (defined $file && $file ne '') ? { file => $file } : {};
	# The same rule for the text: an empty editor on a resume/pause/delay press
	# carries no note, so the row keeps the one it already has.
	my $notes_update = (defined $notes && $notes ne '') ? { notes => $notes } : {};
	my $end_notes_update = (defined $notes && $notes ne '') ? { end_notes => $notes } : {};
	my $mute = $c->param('mute');
	my $words = $c->param('words');


	my $time_definition = &subs::rightNow();
	my $appointments;
	my $results = &subs::db_query("select max(timestamp) as file,timestamp,notes,app,duration,type,status,amount,unit,account from appointments where app=? and timestamp <=? and type != 'note' order by timestamp", $app,$time_definition);
	$appointments = $results->hashes;
	$results = &subs::db_query("select min(timestamp) as file,timestamp,notes,app,duration,type,status,amount,unit,account from appointments where app=? and timestamp >=? and type != 'note' order by timestamp", $app,$time_definition);
	push @{$appointments}, @{$results->hashes};
	$seg->('read');
	# An app with nothing logged yet is created by whatever the person logged, but a
	# stop/cancel/resume/pause/delay has no session to act on and must not mint one -
	# on a peer that had not yet synced this app, coercing a stop to "add" wrote a
	# spurious appointment that then rode the mesh back as a duplicate. A start or
	# record is a real session: keep it so its defaults start on the first press too.
	if (scalar @{$appointments} == 0 && $type !~ /^(?:stop|cancel|resume|pause|delay|usual|pre_usual|start|record)$/) { $type = "add" };
	my $pos = &subs::setting_grabber({ app => $app, setting => 'pos' } ) || 'idea';
	$notes = &subs::note_encrypter(&subs::session_suds($c),$notes) if $notes;

	my ($status,$announced_time);

	my $warranty_holder = $timestamp;
	$warranty_holder = $server_time if $server_time > $timestamp;
	my $warranty_spec = $c->param('warranty');
	my $warranty_typed = (defined $warranty_spec && $warranty_spec =~ /\S/) ? 1 : 0;
	$warranty_spec = &subs::setting_grabber({ app => $app, setting => 'warranty' }) unless defined $warranty_spec && $warranty_spec =~ /\S/;
	$warranty_spec = '-10y' unless defined $warranty_spec && $warranty_spec =~ /\S/;
	my $warranty = &warranty_resolve($warranty_spec, $warranty_holder, 1);
	$warranty = &subs::ago_calc($warranty_spec, $warranty_holder) unless defined $warranty;
	# A warranty typed behind its own record would expire the row on the next
	# haircut. Keep the app's default instead, so the press still writes a
	# usable record; the field's own reading marks the refused value.
	if ($warranty_typed && (!defined $warranty || $warranty <= $warranty_holder)) {
		my $fallback = &subs::setting_grabber({ app => $app, setting => 'warranty' }) || '-10y';
		my $resolved = &warranty_resolve($fallback, $warranty_holder, 1);
		$resolved = &subs::ago_calc($fallback, $warranty_holder) unless defined $resolved;
		$warranty = $resolved if defined $resolved && $resolved > $warranty_holder;
	}
	$returner->{'warranty'} = $warranty;
	my $usual_schedule = &subs::setting_grabber({ app => $app, setting => 'schedule' });
	# Not expanded here. A usual schedule can name hundreds of future repeats, and
	# each one is an existence check and a write; expanding it before the header is
	# what made a press wait. It runs after the branch, behind the header below.
	my $seen = 'yes';
	if ($timestamp > &subs::rightNow() + 1000) {
		$seen = undef;
	}

	if ($type eq 'start' || $type eq 'record') {
		my $jdata;
		if ($type eq 'record') {
			# A media button names its source on the press itself (video, audio,
			# screen); a plain record press follows the app's own setting. Only a
			# source this build knows is written, so a stray parameter cannot put
			# an unknown recorder in the row the Alarm loop later reads.
			my $recording_type = &record_source_param($c->param('recorder'))
				|| &subs::setting_grabber({ app => $app, setting => 'record' })
				|| 'system';
			my $machine = $c->param('remote_signatorial') || '';
			my $here = $capture_here;
			my $screen_source = $c->param('screen') || '';
			my $screen_name = $c->param('screen_name') || '';
			my $dat = { recorder => $recording_type, machine => $machine };
			if ($recording_type eq 'video') {
				$seen = undef;
				$dat->{'camera'} = $camera;
			}
			elsif ($recording_type eq 'audio') {
				$seen = undef;
			}
			elsif ($recording_type eq 'screen') {
				$seen = undef;
				# The id is a row (screen:0, window:2); the name is the label a
				# remote recorder can match after the list differs.
				$screen_source = '' unless $screen_source =~ /\A(?:screen|window):\d+\z/;
				$screen_name =~ s/[\x00-\x1f]//g;
				$screen_name = substr($screen_name, 0, 300);
				$dat->{'screen'} = $screen_source if length $screen_source;
				$dat->{'screen_name'} = $screen_name if length $screen_name;
			}
			elsif ($recording_type eq 'video_front') {
				$dat->{'camera'} = $camera;
			}
			elsif ($recording_type eq 'security') {
				&record_video({ app => $app, uuid => $uuid, timestamp => $timestamp }) if $seen eq 'yes' && $here;
			}
			else {
				&record_audio({ app => $app, uuid => $uuid, timestamp => $timestamp }) if $seen eq 'yes' && $here;
			}
			$jdata = encode_json $dat;
		}
		# A music play is filed by content, not by the path it sat at when it
		# played: the digest of the local file (when the server holds it) is
		# the durable identity across moves, and media_key - the file_uuid
		# the client sent - is the fallback for a file the server cannot
		# digest. A record's own jdata above is left untouched.
		if (($source // '') eq 'music' && !defined $jdata) {
			my %music_data;
			my $digest = ($file && -e $file) ? eval { &subs::music_media_digest($file) } : undef;
			$music_data{'digest'} = $digest if defined $digest && length $digest;
			my $media_key = $c->param('media_key');
			$music_data{'media_key'} = $media_key if defined $media_key && length $media_key;
			$jdata = encode_json(\%music_data) if keys %music_data;
		}

		# The parent this hand-made session belongs to: a catalogue name is not
		# unique (programming is an option of laydown, office and garage_office),
		# so only the app whose session is still running may take it.
		my $source_link = &subs::source_parent_link($app, $timestamp);
		my $source_uuid = $source_link ? $source_link->{'parent_uuid'} : undef;

		# Only a length the reader understood may schedule a stop. A player
		# whose element has no length sends "NaNs"; read as "present", that
		# used to schedule a stop one millisecond after the start.
		my $stop_timestamp = ($duration_readable && $c->param('duration') =~ /[a-zA-Z0-9]/) ? $timestamp - ((abs $duration) * -1) : undef;
		# A live start that is already here (a replay delivered twice) is the same
		# press, not a second session: reuse the open row and refresh it instead of
		# minting a twin uuid the stop will never name. Only a live start is deduped;
		# a scheduled one waits for its own time and the stop paths settle it.
		my $twin = $seen eq 'yes' && $type eq 'start' && !length $subtype
			? (&subs::session_open_near($app, $type, $timestamp, 2000))->[0]
			: undef;
		# A media row left open by a player that never wrote its stop (a reload
		# on a version bump) is adopted by the next play instead of twinned.
		$twin = $music_open_twin if !$twin && $music_open_twin;
		if ($twin && $twin->{'uuid'}) {
			$uuid = $twin->{'uuid'};
			$c->param('uuid' => $uuid);
			my $twin_update = { server_time => $server_time, seen => $seen };
			if (($source // '') eq 'music') {
				$twin_update->{'file'} = $file if defined $file && length $file;
				$twin_update->{'unit'} = $unit if defined $unit && length $unit;
				$twin_update->{'account'} = $account if defined $account && length $account;
				$twin_update->{'data'} = $jdata if defined $jdata && length $jdata;
			}
			&subs::db_update('appointments', $twin_update, { uuid => $uuid, app => $app });
		}
		else {
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			unit => $unit,
			quantity => $quantity,
			project => $project,
			type => $type,
			subtype => (length $subtype ? $subtype : undef),
			status => $status,
			duration => (abs $duration) * -1,
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			data => $jdata,
			'pos' => $pos,
			warranty => $warranty + (abs $duration),
			source => $source,
			account => $account,
			uuid => $uuid,
			seen => $seen,
			source_uuid => $source_uuid,
			stop_timestamp => $stop_timestamp,
			browser_tab_id => $browser_tab_id
		});
		}
		# One play at a time: a new music start replaces whatever was playing,
		# so any other row still open as a music start is closed at this press.
		# The player's own stop is best-effort (async, and lost when it races a
		# reload or a slow request); left open, the previous show read as still
		# playing until its scheduled stop, a whole episode later. The twin
		# above already handled this same track; this is every other track.
		if (($source // '') eq 'music' && $seen eq 'yes') {
			my $stale = eval { return &subs::db_query("select uuid, app, timestamp from appointments where source = 'music' and type in ('start', 'record') and (stop_seen is null or stop_seen = '') and uuid is not ? and cast(timestamp as integer) <= ?", $uuid, $timestamp)->hashes } || [];
			foreach my $old (@{$stale || []}) {
				next unless $old->{'uuid'};
				my $span = $timestamp - (0 + ($old->{'timestamp'} // $timestamp));
				$span = 0 if $span < 0;
				&subs::db_update('appointments', { type => 'stop', duration => $span, stop_seen => 'yes', stop_timestamp => $timestamp, server_time => $server_time }, { uuid => $old->{'uuid'} });
			}
		}
		# A start that names a running parent as its model or option belongs in
		# that parent's list: the details view reads the list, not source_uuid.
		&subs::source_model_option_add($source_link->{'parent_uuid'}, $source_link->{'table'}, {
			uuid => $source_link->{'catalog'}->{'uuid'},
			name => $app,
			timestamp => $timestamp,
			quantity => $quantity || $source_link->{'catalog'}->{'quantity'},
			unit => $unit || $source_link->{'catalog'}->{'unit'},
			delay_start => $source_link->{'catalog'}->{'delay_start'},
			delay_stop => $source_link->{'catalog'}->{'delay_stop'},
		}) if $source_link;
		# The header goes out the instant the row is written, before the toggle, the
		# automation and the default model/option sessions: those can wait, the
		# person watching the header cannot.
		($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp, skip_toggle => ($seen eq 'yes' ? 1 : 0) });
		$seg->('hdr');
		# The relay/toggle and the automation are driven here, inline: they schedule
		# hardware jobs on this process's loop, and a forked child has no live loop to
		# run them on - the press started the appointment but never threw the switch.
		&subs::setting_setter({ app => $app, setting => 'toggle', value => 'on', timestamp => $timestamp }) if $seen eq 'yes';
		&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $app, 'state' => 'on', timestamp => $timestamp });
		&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $app, 'state' => 'off', timestamp => $stop_timestamp }) if $stop_timestamp;
		# The row and its header are out. The default model/option sessions can start
		# (or stop) a chain of child appointments and take seconds; they run in their
		# own process so the reply and this worker are free.
		my $fork_c = $c;
		my $fork_app = $app;
		my $fork_uuid = $uuid;
		my $fork_timestamp = $timestamp;
		my $fork_duration = $duration;
		my $fork_type = $type;
		my $fork_project = $project;
		my $fork_init = $init;
		my $fork_unit = $unit;
		my $fork_quantity = $quantity;
		my $fork_manufacturer = $manufacturer;
		&subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			my ($model,$options,$jmodel,$joptions) = &subs::usual_appointment_maker({
				app => $fork_app,
				uuid => $fork_uuid,
				timestamp => $fork_timestamp,
				duration => (abs $fork_duration) * -1,
				type => $fork_type
			},{
				project => $fork_project
			});
			if (!$fork_unit && $model->{'unit'}) {
				$fork_unit = $model->{'unit'};
			}
			elsif (!$fork_unit && $fork_init->{'unit'}) {
				$fork_unit = $fork_init->{'unit'};
			}
			if (!$fork_quantity && $model->{'quantity'}) {
				$fork_quantity = $model->{'quantity'};
			}
			elsif (!$fork_quantity && $fork_init->{'quantity'}) {
				$fork_quantity = $fork_init->{'quantity'};
			}
			if (!$fork_manufacturer && $model->{'manufacturer'}) {
				$fork_manufacturer = $model->{'manufacturer'};
			}
			elsif ($fork_init->{'manufacturer'}) {
				$fork_manufacturer = $fork_init->{'manufacturer'};
			}
			&subs::db_update('appointments', { server_time => &subs::rightNow(), model => $jmodel, options => $joptions, unit => $fork_unit, quantity => $fork_quantity, manufacturer => $fork_manufacturer }, { uuid => $fork_uuid, app => $fork_app });
			&appointment_stock_movement($fork_c, $fork_app, $fork_type, $fork_quantity, $fork_unit, $fork_timestamp, $fork_uuid) if $fork_type eq 'record';
		}, { name => 'appointment models' });
		$seg->('models');

	}
	elsif ($type eq 'stop') {
		my $recording_type = &subs::setting_grabber({ app => $app, setting => 'record' });
		# The session named by the client (a stop carries its uuid) is closed and only
		# it; a stop that names none - or one this machine has not synced - closes the
		# oldest open session. Both manager_reset and appointment_writer resolve this
		# through subs::stop_target_row, so a stop lands on one and the same row.
		my $stop_row = &subs::stop_target_row($app, $target_uuid, $timestamp);
		my $old_appts = $stop_row ? [ $stop_row ] : [];
		my $scheduled_stop = 0;

		foreach my $o ( @{$old_appts} ) {
		#	next;
			my $timestamp1 = $o->{'timestamp'};
			$uuid = $o->{'uuid'};
			$c->param('uuid' => $uuid);
			# A typed length that lands after the press schedules the stop. The
			# recording keeps running until the Alarm reaches that moment, so the
			# checks below must not end it here.
			my $schedules_stop = (($c->param('duration_typed') || '') eq 'yes')
				&& $c->param('duration')
				&& $duration_readable
				&& ($timestamp1 + abs($duration)) > &subs::rightNow() + 1000;
			if ($o->{'type'} eq 'record') {
				my $data = eval { return decode_json $o->{'data'} } || {};
				if ($data->{'recorder'} eq 'security') {
					if ($seen eq 'yes' && !$schedules_stop) {
						&record_video_stop({ app => $app, timestamp => $timestamp1, uuid => $o->{'uuid'} }) if $o->{'uuid'};
						next;
					}
					else { $type = 'record'; };
				}
				elsif ($data->{'recorder'} eq 'system') {
					if ($seen eq 'yes' && !$schedules_stop) {
						&record_audio_stop({ app => $app, timestamp => $timestamp1, uuid => $o->{'uuid'} }) if $o->{'uuid'};
						next;
					}
					else { $type = 'record'; };
				}
				elsif ($seen eq 'yes' && !$schedules_stop) {
					&Websocket::send('music', { console => &Websocket::console_command('jpStop', $o->{'app'}, $data->{'recorder'}, $o->{'uuid'})});
				}
			}
			# The phone sends its remembered duration field on every press, so a live
			# stop always arrived with one and took the backdated branch below: that
			# moved the stop into the future, so stop_seen stayed NULL and the row still
			# read as open ("start becomes stop", "only one at a time"). A live stop
			# therefore ignores a duration it cannot tell apart from that default - but
			# a duration the person typed beside the stop button is their account of
			# this session, and it places the stop at the length they named whether that
			# is behind or ahead of the press. The panel flags a typed duration, so the
			# remembered default still cannot schedule a stop on its own.
			my $live_stop = defined $timestamp
				&& abs($timestamp - &subs::rightNow()) <= &subs::stale_action_ms();
			my $typed_duration = (($c->param('duration_typed') || '') eq 'yes')
				&& $duration_readable
				&& $duration;
			# The player sends the track's length on every press, never a typed
			# session length, so a media stop always measures from the press -
			# even one that arrives late - instead of placing its end at the
			# start plus a track length (which read as a zero-length play).
			my $music_stop = (($o->{'source'} // '') eq 'music' || ($source // '') eq 'music') ? 1 : 0;
			# How much of this session the house set aside as a pause. It is
			# written into the row too, so a read of the data can answer how
			# much was watched without the cache ledger.
			my $paused_ms = 0;
			# A duration the reader did not understand is no duration: take the
			# live stop rather than backdating from the app's usual length.
			if (!$duration_readable || ($music_stop && !$typed_duration) || ($live_stop && !$typed_duration)) {
				# A live stop with no usable duration takes its length from the press
				# time and the row's start, exactly as a stop that carried none always
				# did; the average below learns from it.
				$duration = $timestamp1 - $timestamp;
				# A pause the site tick or the house kept is not part of the
				# session; leave it out of a stop the person writes too.
				my $paused = &subs::session_pause_take($o->{'uuid'});
				$paused_ms = $paused if $paused > 0;
				$duration += $paused if $paused > 0;
				# A media session that merged a glitch or a reload sat out the
				# gap without watching. Moving the stop back by that gap keeps
				# stop - start (what every duration read and the rollup sum)
				# equal to the time actually spent watching, on every machine
				# and without a JSON function.
				if ((($o->{'source'} // '') eq 'music' || ($source // '') eq 'music') && $paused > 0) {
					$timestamp = $timestamp - $paused;
					$duration = $timestamp1 - $timestamp;
				}
				if ($o->{'end_notes'}) {
					my $n = &subs::note_decrypter(&subs::session_suds($c), $o->{'end_notes'}, $o->{'ost'});
					$n .= "\n" . &subs::note_decrypter(&subs::session_suds($c), $notes);
					$notes = &subs::note_encrypter(&subs::session_suds($c), $n);
				}
				# The shared learner, so a session a plate, a timer or a relayed
				# stop ends teaches the app's usual duration as this press does.
				&subs::session_duration_learn($app, $duration);
			}
			else {
				# A backdated stop (time machine, ago, timeshift) keeps this, and so does
				# a live press carrying a duration the person typed: there the duration
				# is how the person says the session really ran (or is to run), so the
				# stop is placed from the start. Do not fold this into the live path
				# above - moving a stop forward without the typed flag is the bug that
				# path avoids.
				$duration = (abs $duration) * -1;
				# A typed length is the person's whole account; the pause ledger
				# is not used, but it must not outlive this stop.
				$paused_ms = &subs::session_pause_take($o->{'uuid'});
				$timestamp = $timestamp1 - $duration;
			}
			# A typed length that ends the session after this press schedules the stop:
			# the row stays the open start/record it was, with a future stop_timestamp
			# and stop_seen NULL, which is the shape the Alarm applies at that moment.
			# Only a typed length reaches here with a future stop (the live path above
			# keeps an untyped one at the press), so the remembered default still
			# cannot schedule anything.
			$scheduled_stop = $timestamp > &subs::rightNow() + 1000 ? 1 : 0;
			if ($scheduled_stop) {
				$type = $o->{'type'};
			}
			elsif ($o->{'type'} eq 'start' || $o->{'type'} eq 'record') {
				$type = 'stop';
			}
			else {
				$type = $o->{'type'};
			}
			# A music stop names how far the play got. Merge those readings
			# into the row's data JSON (keeping the digest, recorder and
			# anything already there); a row whose data does not decode
			# keeps its original text rather than losing it.
			# A stop that names no account keeps the row's own: writing the
			# absent parameter would NULL the gallery a music start filed.
			my $account_write = (defined $account && length $account) ? $account : $o->{'account'};
			my $stop_data = $o->{'data'};
			my $pos_s = $c->param('pos_s');
			my $watched_s = $c->param('watched_s');
			my $dur_s = $c->param('dur_s');
			my $stop_media_key = $c->param('media_key');
			my $music_row = (($o->{'source'} // '') eq 'music' || ($source // '') eq 'music') ? 1 : 0;
			if ((defined $pos_s && $pos_s =~ /\A-?\d+(?:\.\d+)?\z/)
				|| (defined $watched_s && $watched_s =~ /\A-?\d+(?:\.\d+)?\z/)
				|| (defined $dur_s && $dur_s =~ /\A-?\d+(?:\.\d+)?\z/)
				|| (defined $stop_media_key && length $stop_media_key)
				|| ($music_row && $paused_ms > 0)) {
				my $existing_data = eval { (defined $o->{'data'} && length $o->{'data'}) ? decode_json($o->{'data'}) : {} };
				if (!$@ && ref $existing_data eq 'HASH') {
					$existing_data->{'pos_s'} = $pos_s + 0 if defined $pos_s && $pos_s =~ /\A-?\d+(?:\.\d+)?\z/;
					$existing_data->{'watched_s'} = $watched_s + 0 if defined $watched_s && $watched_s =~ /\A-?\d+(?:\.\d+)?\z/;
					$existing_data->{'dur_s'} = $dur_s + 0 if defined $dur_s && $dur_s =~ /\A-?\d+(?:\.\d+)?\z/;
					$existing_data->{'media_key'} = $stop_media_key if defined $stop_media_key && length $stop_media_key;
					# The gap a merged play left out is not viewing; it is kept
					# beside the row so a reader can say how much was watched.
					$existing_data->{'pause_ms'} = $paused_ms if $music_row && $paused_ms > 0;
					$stop_data = eval { encode_json($existing_data) } || $o->{'data'};
				}
			}
			# A music play that never reached the house's floor was never a play:
			# the appointment it opened is deleted and tombstoned, so the skip
			# leaves this machine's history and the mesh's instead of sitting in
			# it. The floor is ten seconds watched or ten percent of the file,
			# whichever is lower, judged on watched time - never the file
			# position a resume or seek landed on. A play that cleared it is
			# marked played on the row (the reads then count it without
			# re-deriving the floor); a row the player already flagged played
			# stands unless this stop carries a watched reading under the
			# floor, and a stop carrying no usable length is left alone,
			# never guessed away.
			if ($music_row && $seen eq 'yes' && !$scheduled_stop && $o->{'uuid'}) {
				my $play_data = eval { (defined $stop_data && length $stop_data) ? decode_json($stop_data) : {} };
				$play_data = {} if $@ || ref $play_data ne 'HASH';
				my $play_flagged = ($play_data->{'played'} && $play_data->{'played'} == 1) ? 1 : 0;
				my $has_watched = (defined $play_data->{'watched_s'} && $play_data->{'watched_s'} =~ /\A-?\d+(?:\.\d+)?\z/) ? 1 : 0;
				my $heard_s = $has_watched ? ($play_data->{'watched_s'} + 0) : (($play_data->{'pos_s'} || 0) + 0);
				my $length_s = ($play_data->{'dur_s'} || 0) + 0;
				if ($length_s > 0 && (!$play_flagged || $has_watched)) {
					my $need_s = 0.10 * $length_s;
					$need_s = 10 if $need_s > 10;
					if ($heard_s < $need_s) {
						# The row goes, and the stop write below finds nothing to
						# update, so a skip leaves no appointment behind on this
						# machine or on any peer the tombstone reaches. The header
						# still renders after the write, as every press does.
						&subs::records_tombstone($app, $o->{'uuid'});
					}
					else {
						$play_data->{'played'} = 1;
						$stop_data = eval { encode_json($play_data) } || $stop_data;
					}
				}
			}
			if ($seen eq 'yes') {

				&subs::db_update('appointments', {
					project => $project,
					type => $type,
					duration => $duration,
			#		timestamp => $timestamp,
					end_notes => $notes,
					server_time => $server_time,
					app => $app,
					'pos' => $pos,
					warranty => $warranty,
					source => $source,
					account => $account_write,
					data => $stop_data,
					stop_seen => $timestamp <= &subs::rightNow() + 1000 ? 'yes' : undef,
					stop_timestamp => $timestamp,
				}, {
					app => $app,
					uuid => $o->{'uuid'}
				});
			}
			else {
				&subs::db_update('appointments', {
					project => $project,
					duration => $duration,
			#		timestamp => $timestamp,
					end_notes => $notes,
					server_time => $server_time,
					app => $app,
					'pos' => $pos,
					warranty => $warranty,
					source => $source,
					account => $account_write,
					data => $stop_data,
					stop_seen => $timestamp <= &subs::rightNow() + 1000 ? 'yes' : undef,
					stop_timestamp => $timestamp >= &subs::rightNow() + 1000 ? $timestamp : undef,
				}, {
					app => $app,
					uuid => $o->{'uuid'}
				});
			}
			($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => ($scheduled_stop ? &subs::rightNow() : $timestamp), skip_toggle => ($seen eq 'yes' ? 1 : 0) });
			$seg->('stop_hdr');
			# A scheduled stop is still running: the Alarm closes the row, stops its
			# children and turns the toggle off when the stop_timestamp arrives. Doing
			# that here would paint the session over while it still runs, so only a
			# stop that lands now does the work at the press.
			unless ($scheduled_stop) {
				&subs::setting_setter({ app => $app, setting => 'toggle', value => 'off', timestamp => $timestamp }) if $seen eq 'yes';
				# a start carries the amount; this stop is when the session is finished,
				# so it is the one movement the session makes. A record moved at creation
				# and is not moved again here.
				if (($o->{'type'} || '') eq 'start') {
					my $stock_qty = (defined $quantity && $quantity =~ /[0-9]/) ? $quantity : $o->{'quantity'};
					my $stock_unit = (defined $unit && $unit ne '') ? $unit : $o->{'unit'};
					&appointment_stock_movement($c, $app, 'stop', $stock_qty, $stock_unit, $timestamp, $uuid, $duration);
				}
				&subs::intelligent_automation_toggle({ appt_uuid => $o->{'uuid'}, app => $app, 'state' => 'off', timestamp => $timestamp });
				my $sources = &subs::db_select('appointments', undef, { source_uuid => $o->{'uuid'} })->hashes;
				my $options = eval { return decode_json $o->{'options'} } || [];
				my $model = eval { return decode_json $o->{'model'} } || {};
				push @{$options}, $model if $model->{'uuid'};
				my %so_seen;
				my %child_apps;
				foreach my $so ( @{$sources} ) {
					next if $so_seen{ $so->{'uuid'} }++;
					push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
					if ( ($so->{'type'} // '') =~ /^(?:start|record)$/ ) {
						my @current_option = grep { $_->{'name'} eq $so->{'app'} } @{$options};
						my $co = $current_option[0];
						my $dur = $so->{'timestamp'} - $timestamp;
						my $ts = $timestamp;
						if ($co->{'delay_stop'}) {
							my $t = &subs::time_abbrev_translator($co->{'delay_stop'});
							$ts = $ts + $t;
							$dur = $dur + $t;
						}
						my $so_data = { stop_timestamp => $ts, duration => $dur, server_time => $server_time };
						if ($ts <= &subs::rightNow()) {
							$so_data->{'type'} = $type;
							$so_data->{'stop_seen'} = 'yes';
						}
						&subs::db_update('appointments', $so_data, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
						$child_apps{ $so->{'app'} } = 1;
						&budget_runner($so->{'app'});

						&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'off', timestamp => $ts });
						&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
					}
				}
				&subs::source_header_printer([ keys %child_apps ], $timestamp);
			}

			&Websocket::send('server', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $o->{'uuid'})});
		}

		# A stop names one row, but a replayed start may have left an open twin
		# beside it (same press, different uuid). One press means one session, so
		# retire the twins too; otherwise a machine that received only the twin
		# keeps showing the appointment as running long after it was stopped. A
		# scheduled stop is still running, and the Alarm closes only the named row,
		# so retiring twins here would close them before the session ends.
		if ($seen eq 'yes' && !$scheduled_stop && $stop_row && $stop_row->{'uuid'}) {
			my $stop_at = $timestamp;
			my %twin_apps;
			foreach my $tw ( @{ &subs::session_twin_rows($app, $stop_row->{'uuid'}, $stop_row->{'timestamp'}, 2000) } ) {
				next unless $tw->{'uuid'};
				my $dur = (0 + $tw->{'timestamp'}) - $stop_at;
				&subs::db_update('appointments', {
					type => 'stop',
					stop_timestamp => $stop_at,
					duration => $dur,
					stop_seen => $stop_at <= &subs::rightNow() + 1000 ? 'yes' : undef,
					seen => 'yes',
					server_time => $server_time
				}, { uuid => $tw->{'uuid'}, app => $app });
				# The twin's own model/option children are sessions of their own
				# apps; close them too or the twin's child keeps running.
				foreach my $so ( @{ &subs::db_query('select uuid,timestamp,app from appointments where source_uuid=? and (type=? or type=?) and stop_seen is null', $tw->{'uuid'}, 'start', 'record')->hashes || [] } ) {
					my $sdur = (0 + $so->{'timestamp'}) - $stop_at;
					&subs::db_update('appointments', {
						type => 'stop',
						stop_timestamp => $stop_at,
						duration => $sdur,
						stop_seen => $stop_at <= &subs::rightNow() + 1000 ? 'yes' : undef,
						seen => 'yes',
						server_time => $server_time
					}, { uuid => $so->{'uuid'} });
					$twin_apps{ $so->{'app'} } = 1;
				}
			}
			&subs::source_header_printer([ keys %twin_apps ], $timestamp);
		}

	}
	elsif ($type eq 'cancel') {
		my $timestamp1 = &subs::db_select('appointments', ['uuid','timestamp'], { app => $app, type => 'start' })->hash;
		$uuid = $timestamp1->{'uuid'};
		$duration = $timestamp - $timestamp1->{'timestamp'};
		&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $app, 'state' => 'off', timestamp => $timestamp1->{'timestamp'} });
		&subs::db_update('appointments', {
			type => 'cancel',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			server_time => $server_time
		},
		{
			app => $app,
			uuid => $uuid,
		});
		($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp }); 
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		my %child_apps;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			if ( ($so->{'type'} // '') =~ /^(?:start|record)$/ ) {
				&subs::db_update('appointments', { type => $type, duration => $duration, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
				$child_apps{ $so->{'app'} } = 1;
				&budget_runner($so->{'app'});
				&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'off', timestamp => $so->{'timestamp'} });
				&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
			}
		}
		&subs::source_header_printer([ keys %child_apps ], $timestamp);
	}

	elsif ($type eq 'reset') {
		unless ($c->param('duration')) {
			my $udur = &subs::db_query('select duration from appointments where app=? and type=? order by timestamp DESC LIMIT 20',$app,'stop')->hashes;
			my $ucount = scalar @{$udur};
			my $utotal = 0;
			if ($ucount > 1) {
				foreach my $u ( @{$udur} ) {
					$utotal += $u->{'duration'};
				}
				$duration = $utotal / $ucount;
			}
			else {
				my $sduration = eval { return &subs::db_select('settings', ['value'], {app => $app, setting => 'duration', device => $device })->hash->{value} };
				if ($sduration && $duration == undef) {
					$sduration = &subs::time_abbrev_translator($sduration);
					$duration = $sduration;
				}
			}
		}
		if ($duration < 0) {
			$duration = $duration * -1;
		}

		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			type => $type,
			status => 'usual',
			duration => $duration,
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});
		($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp }); 


		my ($model,$options,$jmodel,$joptions) = &subs::usual_appointment_maker({
			app => $app,
			uuid => $uuid,
			timestamp => $timestamp,
			duration => (abs $duration),
			type => $type
		}, {
			project => $project
		});
		if (!$unit && $model->{'unit'}) {
			$unit = $model->{'unit'};
		}
		elsif (!$unit && $init->{'unit'}) {
			$unit = $init->{'unit'};
		}
		if (!$quantity && $model->{'quantity'}) {
			$quantity = $model->{'quantity'};
		}
		elsif (!$quantity && $init->{'quantity'}) {
			$quantity = $init->{'quantity'};
		}
		if (!$manufacturer && $model->{'manufacturer'}) {
			$manufacturer = $model->{'manufacturer'};
		}
		elsif ($init->{'manufacturer'}) {
			$manufacturer = $init->{'manufacturer'};
		}
		&subs::db_update('appointments', { server_time => &subs::rightNow(), model => $jmodel, options => $joptions, unit => $unit, quantity => $quantity, manufacturer => $manufacturer }, { uuid => $uuid, app => $app });
	}
	elsif ($type eq 'usual' || $type eq 'pre_usual') {
		# The usual and the pre-usual replay the app's learned kind instead of
		# writing one generic row. The profile settles the kind (or asks); the
		# writer in UsualWrite.pm stamps the parent at the press, anchors the
		# tasks to it and dispatches the row to the writer its kind names.
		my $profile = &subs::usual_profile($app, now => $timestamp);
		# A length the person typed on this press is the anchor; otherwise the
		# profile's weighted median; otherwise the app's own usual length. A
		# typed value the reader could not parse is not a typed length.
		my $duration_typed = (($c->param('duration_typed') // '') eq 'yes' && $duration_readable) ? 1 : 0;
		my $D;
		if ($duration_typed) {
			$D = abs($duration);
		}
		elsif (($profile->{'duration'} // 0) > 0) {
			$D = abs($profile->{'duration'});
		}
		else {
			my $fallback = $usual_duration;
			$fallback = &subs::setting_grabber({ app => $app, setting => 'duration' })
				unless defined $fallback && length "$fallback";
			my $read = &duration_read($fallback);
			$D = defined $read ? abs($read) : 0;
		}
		my $result = &subs::usual_apply($c,
			app => $app,
			kind => $type,
			signature => ($c->param('usual_kind') // ''),
			remember => (($c->param('usual_remember') // '') eq 'on') ? 1 : 0,
			confirm => (($c->param('usual_confirm') // '') eq 'on') ? 1 : 0,
			timestamp => $timestamp,
			server_time => $server_time,
			uuid => $uuid,
			profile => $profile,
			duration => $D,
			project => $project,
			quantity => $quantity,
			unit => $unit,
			manufacturer => $manufacturer,
			notes => $notes,
			file => $file,
			pos => $pos,
			warranty => $warranty,
			source => $source,
			seen => $seen,
			browser_tab_id => $browser_tab_id,
			capture_machine => $capture_machine,
			capture_here => $capture_here,
		);
		if (!$result) {
			$returner->{'usual_error'} = &subs::ui('The usual could not be repeated.');
			return $returner;
		}
		if ($result->{'usual_ask'}) {
			# Nothing was written: the UI asks which kind and re-posts with it.
			$returner->{'usual_ask'} = $result->{'usual_ask'};
			return $returner;
		}
		if ($result->{'no_usual'} || $result->{'usual_error'}) {
			$returner->{'usual_error'} = $result->{'usual_error'} // $result->{'error'}
				// &subs::ui('The usual could not be repeated.');
			return $returner;
		}
		$uuid = $result->{'uuid'} if defined $result->{'uuid'} && length "$result->{'uuid'}";
		$c->param('uuid' => $uuid);
		$returner->{'uuid'} = $uuid;
		$returner->{'usual_kind'} = $result->{'signature'}
			if defined $result->{'signature'} && length "$result->{'signature'}";
		# The profile the press just used is the line's answer, so the client can
		# paint it from this reply instead of asking /manager/usual a second time.
		$returner->{'usual_line'} = &subs::usual_summary_line($profile, $result->{'signature'})
			if defined $result->{'signature'} && length "$result->{'signature'}";
		$appt_header = $result->{'appt_header'};
		$header_appts = $result->{'header_appts'};
		$returner->{'usual_capture'} = $result->{'capture'} if $result->{'capture'};
	}
	elsif ($type =~ 'sms' && $device eq 'mobile') {
		my $data = {};
		$digits = &subs::setting_grabber({ app => $app, setting => 'phone' });
		($data->{'digits'},$data->{'message'}) = &sms_message_send($digits,$c->param('notes'));

		$data = &subs::note_encrypter($c->{'suds'}, encode_json $data);
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			unit => $unit,
			project => $project,
			type => 'sms',
			status => 'sms',
			duration => '500',
			data => $data,
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});

	}
	elsif ($type eq 'renew') {

		# Renew re-anchors every record's warranty to the one just chosen: the value
		# typed in the card, or the app's setting when the field was blank, resolved
		# once above. The old branch re-read the stored setting and ignored the typed
		# value, so a renewal silently restored the old warranty to every record - and
		# it read a bare length the opposite way from warranty_resolve, which could
		# put a whole app's history in the past. A renewal that resolves behind now
		# would be swept by alarm_haircut, so nothing is written in that case.
		my $renew_ok = &subs::warranty_renewal_ok($warranty, &subs::rightNow());
		$log->info('renew for ' . $app . ' refused: warranty ' . ($warranty // '') . ' is not ahead of now') unless $renew_ok;
		if ($renew_ok) {
			my $appt_db = &subs::db_query('select * from appointments where app = ?',$app);
			my $sames = $appt_db->hashes;
			# Whether a page has this app open does not change from record to
			# record. Asked inside the loop it scanned the whole websockets table
			# once per appointment: 20ms x 7,792 rows for vape, the minute-long
			# renew that held every later press behind it.
			my $open_windows = &subs::db_query('select * from websockets where windows like ? and server_time > ? and windows is not null order by timestamp DESC',
				'%app":"' . $app . '%', $server_time - 5000)->hashes;
			foreach my $same (@{$sames}) {
				my $new_warranty = &subs::warranty_renewed($warranty, $warranty_holder, $same->{'timestamp'});
				&subs::db_update('appointments', {
					warranty => $new_warranty,
					server_time => &subs::rightNow()
				},
				{
					app => $same->{'app'},
					uuid => $same->{'uuid'}
				});
			}
			# One refresh for the app: the page knows which detail it is showing,
			# so an empty uuid asks it to redraw the open detail(s). Sending one
			# message per historic row made every page post a detail request for
			# each of them.
			if (scalar @{$open_windows} > 0) {
				&Websocket::send('server', { console => &Websocket::console_command('appointmentDetailGrabber', $app, '')});
			}
		}
	}
elsif ($type eq 'delay') {
		my $appt = &subs::db_select('appointments', undef, {app => $app, type => ['record','start'] }, { -desc => 'timestamp' })->hashes->[0];
		my $timestamp1 = $appt->{'timestamp'};
		$duration = $appt->{'duration'} ? $appt->{'duration'} : $timestamp - $appt->{'timestamp'};
		my $delay = &duration_read($c->param('duration'));
		my $stop_timestamp = defined $delay ? $timestamp + abs($delay) : $appt->{'stop_timestamp'} ? $timestamp + (abs $duration): undef;
		$uuid = $appt->{'uuid'};
		&subs::db_update('appointments', {
			unit => $unit,
			project => $project,
			type => 'start',
			status => 'start',
			timestamp => $timestamp,
			%{$notes_update},
			server_time => $server_time,
			%{$file_update},
			duration => $duration,
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			seen => $seen,
			stop_timestamp => $stop_timestamp,
			stop_seen => $stop_timestamp && $stop_timestamp <= $server_time + 1000 ? 'yes' : undef
		}, {
			app => $app,
			uuid => $uuid
		});
		($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp }); 
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		my %child_apps;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			if ( ($so->{'type'} // '') =~ /^(?:start|record)$/ ) {
				&subs::db_update('appointments', { type => 'start', timestamp => $timestamp, duration => $duration, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
				$child_apps{ $so->{'app'} } = 1;
				&budget_runner($so->{'app'});
				&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
			}
		}
		&subs::source_header_printer([ keys %child_apps ], $timestamp);
	}
	elsif ($type eq 'pause') {
		my $last = &subs::db_select('appointments', undef, {app => $app, type => 'start' })->hashes->[0];
		my $timestamp1 = $last->{'timestamp'};
		$uuid = $last->{'uuid'};
		$duration = $timestamp - $timestamp1;
		&subs::db_update('appointments', {
			unit => $unit,
			project => $project,
			type => 'pause',
			status => 'paused',
			duration => $duration,
			timestamp => $timestamp,
			%{$end_notes_update},
			server_time => $server_time,
			%{$file_update},
			warranty => $warranty,
			source => $source,
			seen => $seen
		}, {
			app => $app,
			uuid => $uuid
		});
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		my %child_apps;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			&subs::db_update('appointments', { type => 'pause', status => 'paused', timestamp => $timestamp, duration => $duration, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
			$child_apps{ $so->{'app'} } = 1;
			&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
		}
		&subs::source_header_printer([ keys %child_apps ], $timestamp);
	}
	elsif ($type eq 'resume') {
		# The row is named by the pre-relay resolution above. A resume that names
		# none (an older caller) still reopens the newest stop/cancel, with the
		# same bound the pre-relay resolution applies: at or before the press.
		my $old = [];
		if ($target_uuid) {
			$old = &subs::db_query('select * from appointments where app = ? and uuid = ? and (type = ? or type = ?) order by timestamp DESC LIMIT 1', $app, $target_uuid, 'stop','cancel')->hashes;
		}
		else {
			my $resume_at = $timestamp || &subs::rightNow();
			$old = &subs::db_query('select * from appointments where app = ? and (type = ? or type = ?) and timestamp <= ? order by timestamp DESC LIMIT 1', $app, 'stop','cancel', $resume_at)->hashes;
		}
		# A named row this machine has not synced yet is left alone: the row's
		# own newer copy will arrive by sync. Guessing "the newest" here could
		# reopen a different session.
		if ($old->[0]) {
			# A resume of a session whose parent has already ended continues it on
			# its own, so a later merge of that parent's stop cannot close it again.
			# The answer was decided before the relay; a caller that named the row
			# itself (no pre-relay resolution) is answered here.
			my $detach_source = $c->param('detach_source');
			$detach_source = &subs::source_parent_ended($old->[0]->{'source_uuid'}) ? 'yes' : 'no'
				unless defined $detach_source && length $detach_source;
			$duration = $c->param('duration') =~ /[a-z0-9A-Z]/ ? (abs($duration) * -1) : $timestamp - $old->[0]->{'timestamp'};
			$uuid = $old->[0]->{'uuid'};
			# The media continuation's gap is a pause, not viewing: keep it in
			# the session ledger the close paths already read, so the row's
			# length (stop - start, minus pauses) still says how much was watched.
			&subs::session_pause_add($uuid, $app, $music_resume_gap) if $music_resume_gap > 0;
			my $resume_data = $old->[0]->{'data'};
			if (($source // '') eq 'music' || ($old->[0]->{'source'} // '') eq 'music') {
				my $resume_digest = ($file && -e $file) ? (eval { &subs::music_media_digest($file) } || '') : '';
				my $resume_media_key = $c->param('media_key');
				my $merged = eval { (defined $old->[0]->{'data'} && length $old->[0]->{'data'}) ? decode_json($old->[0]->{'data'}) : {} };
				if (!$@ && ref $merged eq 'HASH') {
					$merged->{'digest'} = $resume_digest if length $resume_digest;
					$merged->{'media_key'} = $resume_media_key if defined $resume_media_key && length $resume_media_key;
					$resume_data = eval { encode_json($merged) } || $old->[0]->{'data'};
				}
			}
			&subs::db_update('appointments', {
					type => 'start',
					status => 'start',
					%{$notes_update},
					unit => $unit,
					project => $project,
					server_time => $server_time,
					%{$file_update},
					'pos' => $pos,
					warranty => $warranty,
					source => $source,
					account => (defined $account && length $account ? $account : $old->[0]->{'account'}),
					data => $resume_data,
					seen => $seen,
					duration => ((abs $duration) * -1),
					stop_timestamp => $c->param('duration') =~ /[a-zA-Z0-9]/ ? $old->[0]->{'timestamp'} + abs(&duration_read($c->param('duration')) // 0) : undef,
					stop_seen => undef,
					($detach_source eq 'yes' ? (source_uuid => undef) : ())
				}, {
					app => $app,
					uuid => $old->[0]->{'uuid'}
				}
			);
			# A resume re-enables the toggle at the press's own moment, not the
			# session's original start: the stop that closed it is newer than that
			# start, so a start-stamped on would be refused as an older toggle event
			# and the app would read stopped after a resume.
			&subs::setting_setter({ app => $old->[0]->{'app'}, setting => 'toggle', value => 'on', timestamp => $timestamp }) if $seen eq 'yes';
			&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $old->[0]->{'app'}, 'state' => 'on', timestamp => $timestamp });
			($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp }); 
			my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

			my %so_seen;
			my %child_apps;
			foreach my $so ( @{$sources} ) {
				next if $so_seen{ $so->{'uuid'} }++;
				push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
				if ( ($so->{'type'} // '') =~ /^(?:stop|cancel|pause)$/ ) {
					# Reopen the child completely. The type alone left stop_seen and the
					# old stop_timestamp behind, so a resumed session's children read as
					# running yet closed - the half-reopened state a Renew produced.
					&subs::db_update('appointments', { type => 'start', stop_seen => undef, stop_timestamp => undef, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
					$child_apps{ $so->{'app'} } = 1;
					&budget_runner($so->{'app'});
					&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'on', timestamp => $timestamp });
					&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
				}
			}
			&subs::source_header_printer([ keys %child_apps ], $timestamp);
		}
	}
	elsif ($type eq 'add') {
		$project = eval { return &subs::db_select('settings', ['app'], { setting => 'pos', value => 'project' },{-desc => 'timestamp'})->hash->{app} } || 'project';
		my $counter = &subs::db_query('select count(*) from appointments where app=?', $app);
		my $count = $counter->hash->{'count(*)'};
		if ($count == 0 && 1 == 0) {
			&subs::db_insert('appointments', {
				app => $app,
				timestamp => $timestamp,
				unit => $unit,
				project => $project,
				type => 'config',
				status => $status,
				duration => $duration,
				start_notes => $notes,
				server_time => $server_time,
				file => $file,
				'pos' => $pos,
				warranty => $warranty,
				source => $source,
				uuid => $uuid,
				seen => $seen,
				browser_tab_id => $browser_tab_id
			});
			$returner->{'added'} = 'yes';
		}
	}
	elsif ($type eq 'camera') {
		my $jdata = encode_json { camera => $camera };

		my $data = {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			unit => $unit,
			type => 'image',
			data => $jdata,
			notes => $notes,
			server_time => $server_time,
			file => '[]',
			duration => '5000',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		};
		&subs::db_insert('appointments', $data);
		($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp }); 
		if ($seen eq 'yes' && $capture_here) {
			my ($file,$ocr) = &take_picture($c,{ timestamp => $timestamp, camera => $camera, uuid => $uuid });
		}
	}
	elsif ($type eq 'scan') {
		my $scandata = {
			timestamp => $timestamp,
			feed => $feed,
			uuid => $uuid,
			app => $app,
			source => $source
		};
		my $jdata = encode_json $scandata;
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			unit => $unit,
			type => 'scan',
			start_notes => $notes,
			server_time => $server_time,
			file => '[]',
			data => $jdata,
			duration => '-10s',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});
		($appt_header, $header_appts) = &subs::appt_header_printer({ app => $app, timestamp => $timestamp }); 
		if ($seen eq 'yes' && $capture_here) {
			my $file = &scan($c, $scandata);
		}
	}
	elsif ($type eq 'telephone') {
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			unit => $unit,
			type => 'telephone',
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			duration => '5000',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});
		my $send_telephone = &send_telephone($app,$c->param('notes'));
	}
	else {
		my $already_running = 0;
		if ($type eq 'note') {
			my $began = &subs::db_query('select * from appointments where app=? and (type=? or type=?) and timestamp <= ? and timestamp < ? order by timestamp desc limit 1',$app,'record','start',$timestamp,&subs::rightNow());
			my $old_appts = $began->hashes;
			foreach my $o ( @{$old_appts} ) {
				my $n = &subs::note_decrypter(&subs::session_suds($c), $o->{'notes'}, $o->{'ost'});
				$n .= "\n" if $n =~ /[a-zA-Z0-9.,]/gi;
				$n .= &subs::note_decrypter(&subs::session_suds($c), $notes);
				$notes = &subs::note_encrypter(&subs::session_suds($c), $n);
				$already_running = $o->{'uuid'};
			}
		}
		if ($type eq 'video' || $type eq 'audio' || $type eq 'screen') { $seen = undef; }
		my $stop_timestamp = $c->param('duration') =~ /[a-zA-Z0-9]/ ? $timestamp - ((abs $duration) * -1) : undef;
		# A day is a date, not a session: anchor it to the house's local
		# midnight and carry the midnight after its last day. The row keeps no
		# item: its band is named by the appointment it was pressed in.
		if ($type eq 'day') {
			my ($day_start, $day_end) = &subs::day_span($timestamp);
			my $day_days = 1;
			my $through = $c->param('day_through') // '';
			if ($through =~ /\S/) {
				my $through_ms = &time_machine_resolve($through, $day_start);
				if (defined $through_ms && $through_ms =~ /^\s*\d+(?:\.\d+)?\s*$/ && $through_ms > $day_start) {
					my (undef, $through_end) = &subs::day_span($through_ms);
					if ($through_end > $day_end) {
						$day_end = $through_end;
						# The two ends are whole dates apart, so rounding the span to
						# the nearest day stays exact across a 23- or 25-hour DST day.
						$day_days = int(($day_end - $day_start) / 86400000 + 0.5);
						$day_days = 1 if $day_days < 1;
					}
				}
			}
			$timestamp = $day_start;
			$stop_timestamp = $day_end;
			$duration = $day_start - $day_end;
			# A schedule repeats the same span: each repeat is anchored to
			# its own first midnight and steps the same count of days.
			$c->param('day_days' => $day_days);
		}

		if ($type eq 'command' || $type eq 'kill') {
			my $settings = &subs::settings_grabber({ app => $app });
			if ($type eq 'command') {
				&subs::run_command($app, $settings->{'command'});
			}
			elsif ($type eq 'kill') {
				&subs::run_command($app, $settings->{'kill'});
			}
		}

		if ($already_running eq 0) {
			my $db_data = {
				app => $app,
				timestamp => $timestamp,
				project => $project,
				unit => $unit,
				type => $type,
				start_notes => $notes,
				server_time => $server_time,
				file => $file,
				duration => ($type eq 'day' ? $duration : '5000'),
				'pos' => $pos,
				warranty => $warranty,
				source => $source,
				uuid => $uuid,
				seen => $seen,
				stop_timestamp => $stop_timestamp,
				browser_tab_id => $browser_tab_id,
				($type eq 'day' ? (subtype => 'event',
					stop_seen => (($stop_timestamp || 0) <= $server_time ? 'yes' : undef)) : ())
			};
			&subs::db_insert('appointments', $db_data);
		}
		else {
			&subs::db_update('appointments', { notes => $notes, server_time => &subs::rightNow() }, { app => $app, uuid => $already_running });
			$uuid = $already_running;
		}

	}
	undef @appointments;


	if ($measure_is_open eq 'true' && ($type eq 'start' || $type eq 'usual')) {
		&appt_measure_writer($c,{ app => $app, uuid => $uuid, timestamp => $timestamp });
	}
	&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $uuid)});

	# The header is already on the wire. A schedule the press typed itself answers
	# in the reply (it may need a clarifying question); the app's usual schedule
	# only writes future repeats, so it runs in its own process.
	if ($c->param('schedule')) {
		my $schedule = &schedule_maker($c, $c->param('schedule'), $timestamp);
		$returner->{'schedule'} = $schedule if $schedule;
		$returner->{'schedule_ask'} = $schedule->{'question'} if $schedule && $schedule->{'ask'};
	}
	elsif ($usual_schedule) {
		my $fork_c = $c;
		my $fork_ts = $timestamp;
		my $fork_schedule = $usual_schedule;
		&subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&schedule_maker($fork_c, $fork_schedule, $fork_ts);
		}, { name => 'schedule repeats' });
	}

	my $todays_date = localtime()->strftime('%A %B %d %Y');
	my $todays_time = localtime()->strftime('%I:%M%P');

#	$appts->{'__stash'}->{'header'} = 'no';
	my $commander;
#	$commander = &subs::run_command($app,$appts->{$app}->{'setting'}->{'record'}) if $appts->{$app}->{'setting'}->{'record'} && $type =~ /record/;
#	&Websocket::send('server', { app => $app, console => &subs::setting_grabber({ app => $app, setting => 'record' }), device => $device, timestamp => $timestamp }) unless $type eq 'stop';
#	&Websocket::send('server', { app => $app, console => &subs::setting_grabber({ app => $app, setting => 'kill' }), device => $device, timestamp => $timestamp }) unless $type eq 'stop';
#	&Websocket::send('server', { app => $app, console => &subs::setting_grabber({ app => $app, setting => 'command' }), device => $device, timestamp => $timestamp }) if $type eq 'command';
#	$commander = &subs::run_command($appts->{$app}->{'setting'}->{'command'}) if $appts->{$app}->{'setting'}->{'command'} && $type =~ /command/;
#	&subs::cache_delete({ app => $app, context => 'template' });

	# The header is already rendered, cached and pushed. The window render is the
	# slow half: a caller that does not read `cv` gets it as a fork that draws and
	# caches the window in the background, so the press no longer waits for it (nor
	# for the default model and option sessions below it).
	my $cv;
	$seg->('branch');
	if ($wants_cv) {
		$cv = &centre_view_grabber({ c => $c, app => $app, timestamp => $timestamp, header => $appt_header, appts => $header_appts, cached => 'no' });
		$returner->{'cv'} = $cv;
	}
	else {
		my $fork_app = $app;
		my $fork_header = $appt_header;
		my $fork_appts = $header_appts;
		&subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&centre_view_grabber({ c => $c, app => $fork_app, timestamp => &subs::rightNow(), header => $fork_header, appts => $fork_appts, cached => 'no' });
		}, { name => 'centre view' });
	}
	&budget_runner($app);
	&padlock_time_extender($c);
	$returner->{'uuid'} = $uuid;
	# The header the press just changed, so the page that pressed it can show the
	# new state even when the live socket is the thing that was asleep.
	$returner->{'header'} = $appt_header if defined $appt_header && length $appt_header;
	unless ($c->param('account') && $c->param('account') eq 'gallery' && &subs::setting_grabber({ app => 'me', setting => 'gallery_appts' }) eq 'off' ) {
	#	&Websocket::send('tab', { app => $app, window => $cv, timestamp => $timestamp });
	}
	# Sealing an app's attached media walks its files, and the reply carries none
	# of them: it is work for a fork, not for the press's wait. Skipped outright
	# when the app does not seal its media (file_encrypter's own no-op), so the
	# common press does not pay for a fork it would never use.
	if (&subs::setting_grabber({ app => $app, setting => 'enc' }) eq 'on') {
		my $suds = &subs::session_suds($c);
		&subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&subs::file_encrypter({ app => $app, suds => $suds });
		}, { name => 'reset file encrypt' });
	}
	# Settle the house's silence from the row this press wrote: a live start or
	# record engages now and a stop releases now, instead of waiting for the next
	# five-second alarm pass. appointment_writer calls the same helper, so both
	# writers agree. A press that opened no session settles nothing.
	if (($theme_movement // '') =~ /^(?:start|stop|record|resume|cancel)$/
		&& ($app // '') ne '' && ($uuid // '') ne '') {
		eval { &subs::silence_appointment_settle($app, $uuid, $c, $timestamp); };
	}
	if ($theme_movement =~ /^(?:start|stop|record|cancel|resume|pause|delay)$/) {
		# The push reaches every open manager, but the press's own screen must not
		# depend on the socket either: send the same bundle back in this reply, so
		# the desk repaints the moment the press lands (and Music/Studio keep their
		# state, because the live apply never re-opens a window).
		my $theme = &subs::appointment_theme_push();
		$returner->{'theme'} = $theme if $theme;
	}
	# The header and the id are already in the reply; re-hanging the line is the
	# slow half and none of the reply needs it. Fork it, return the header now,
	# and push the finished line when it is ready: the press's second request
	# redraws the rail from the view, and the push lands the exact new line.
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		my $anticipatory = &subs::clothesline_anticipatory_settings();
		&subs::hang_to_dry(reuse_head => ($anticipatory->{'on_reset'} ? 0 : 1));
		my $line = eval { return decode_json &subs::clothesline_house_setting('__president', 'clothesline') } || [];
		&Websocket::send('tab', { type => 'clothesline', clothesline => $line, timestamp => &subs::rightNow() });
	}, { name => 'reset tail' });
	&Websocket::send('server', { console => &Websocket::console_command('calculator') });
	$seg->('tail');
	$log->info('reset segments ' . ($type // '?') . ' ' . $app . ': ' . join(' ', @seg_times));
	return $returner;
}

1;
