package subs;

# Generate: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock :DEFAULT);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our %accounting_account_cache;
# A fingerprint of the code this machine is actually running. There is no
# .git on the remote machines (remote_rsync excludes it), so the source files
# themselves are hashed; when a .git is present the commit is reported too.
# Computed once per process and memoised - the app only re-reads its code on a
# restart, so the values cannot change under it.
our $code_revision_cache;
our $database;
our $device;
our $gb;
our $jawn_version_cache;
# The asset-only landing marker (see code_revision): a stat per call, and the
# whole-second clock that keeps jawn_version from statting on every call.
our $jawn_version_marker_checked_at;
our $jawn_version_marker_seen_at;
our $log;
our %m;

sub generate_ai_media {
  my ($data) = @_;
	my $kind = $data->{'kind'} || 'image';
	my $c = &subs::controller_builder();
	my $msg_uuid = $data->{'msg_uuid'};
  my $ua       = $data->{'ua'};
  my $prompt   = $data->{'prompt'};
  my $settings = $data->{'settings'};
	my $conversation = $data->{'conversation'};
	my $mail_contact = $data->{'mail_contact'};
	my $start_timestamp = &subs::rightNow();
	# Unclaimed media (a Guide associate, or Pen with no name for the chat) lands
	# on the Camera app, where it waits a week to be claimed onto an appointment.
	my $unclaimed = ($data->{'unclaimed'}) ? 1 : 0;
	my $app = $unclaimed ? 'camera' : $mail_contact;
	if (!$unclaimed && $conversation->{'chatbot_conversation_name'}) {
		$app = $conversation->{'chatbot_conversation_name'};
	}
	$app = &subs::unformat_name($app);

  $log->info('generate media: ' . ($data->{'kind'} // 'media') . ' for ' . $app . ' (' . join(',', sort keys %{$data}) . ')');
	# the media comes through the Plat generation model for this kind; the
	# storing, the appointment and the reply are this routine's own work. The
	# agent's fallback is tried when the primary fails (an outage, no credit).
	my $role = $kind eq 'image' ? 'text_to_image_assistant' : $kind eq 'audio' ? 'text_to_audio_assistant' : 'text_to_video_assistant';
	my ($primary, $fallback) = &subs::ai_role_models($role);
	my %gen_seen;
	my @gen_candidates = grep { !$gen_seen{$_}++ } grep { defined $_ && length $_ } ($data->{'model'}, $primary, $fallback);
	my ($binary, $mime, $gen_err);
	foreach my $candidate ( @gen_candidates ) {
		($binary, $mime, $gen_err) = ($kind eq 'image')
			? &subs::ai_text_to_image({ prompt => $prompt, model => $candidate })
			: &subs::ai_text_to_media($kind, { prompt => $prompt, model => $candidate });
		last if defined $binary && length $binary;
		&subs::say_it('AI: ' . $kind . ' with ' . $candidate . ' failed (' . ($gen_err || 'nothing returned') . ')') if @gen_candidates > 1;
	}
	if ($gen_err || !defined $binary || !length $binary) {
		$log->error(ucfirst($kind) . ' generation failed: ' . ($gen_err || 'nothing returned'));
		return undef;
	}
	my $upload_type = $kind;
	my $filename = $kind . '_' . &subs::rightNow() . ($kind eq 'image' ? '.png' : $kind eq 'audio' ? '.mp3' : '.mp4');
	my $setting = ($kind eq 'image' ? 'photo_location' : $kind eq 'audio' ? 'music_location' : 'video_location');
	my $folder = &subs::setting_grabber({ app => 'misc', setting => $setting, device => $device });
	my $location = $folder ? (&subs::home($folder) . '/' . &subs::path_name($app)) : '';
	my $public_dir = $location || &subs::home('~/Public/generated_' . $kind);
	File::Path::make_path($public_dir) unless -d $public_dir;

	my $file_path = $public_dir . '/' . $filename;
	write_file($file_path, $binary);
	my $ocr;
	if ($kind eq 'image') {
		my $resolution = &subs::setting_grabber({ app => 'misc', setting => 'photo_size' } ) || '1920x1080';
		unless (lc $resolution eq 'raw') {
			my ($w, $h) = &subs::image_resolution_parts($resolution);
			my $resized = ($w && $h) ? &subs::image_bridge_resize($file_path, $w, $h) : undef;
			system('magick', $file_path, '-resize', $resolution, $file_path) unless $resized;
		}
		$ocr = &subs::ocr_reader($c,$file_path);
	}
	# a still thumbnail for image and video, made up front so the unclaimed
	# pool can show it at once instead of waiting on the full file
	my $thumb;
	if ($upload_type eq 'image' || $upload_type eq 'video') {
		my $thumb_dir = $public_dir . '/.thumbs';
		File::Path::make_path($thumb_dir) unless -d $thumb_dir;
		my $t = $thumb_dir . '/' . $filename;
		$t =~ s/\.[^.]+$/.png/;
		my $thumbnail_size = &subs::setting_grabber({ app => 'misc', setting => 'thumbnail_size' }) || 'none';
		if ($thumbnail_size ne 'none') {
			my ($max) = $thumbnail_size =~ /(\d+)/;
			# The bridge makes the still itself (a video frame via
			# MediaMetadataRetriever); a desktop keeps the pipeline.
			my $native = &subs::image_bridge_thumbnail($file_path, $max || 256, $t);
			unless ($native) {
				my $cmd = ($upload_type eq 'video')
					? 'ffmpeg -nostdin -ss ' . &subs::thumbnail_seek_position() . ' -i ' . &subs::shell_quote($file_path) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize ' . &subs::shell_quote($thumbnail_size) . ' ' . &subs::shell_quote($t)
					: 'magick ' . &subs::shell_quote($file_path) . ' -resize ' . &subs::shell_quote($thumbnail_size) . ' ' . &subs::shell_quote($t);
				`$cmd`;
			}
			$thumb = $t if -e $t;
		}
	}
	my $appt_uuid = &subs::random_string_creator(33);
	my $file_uuid = &subs::random_string_creator(21);
	my $u_data = [{ server_time => &subs::rightNow(), appt_uuid => $appt_uuid, mail_uuid => $msg_uuid, ocr => $ocr, f => $file_path, uuid => $file_uuid, type => $upload_type }];
	$u_data->[0]->{'thumb'} = $thumb if $thumb;
	$log->info('generate media file: ' . $appt_uuid . ' ' . $file_uuid . ' (' . ($upload_type // '') . ')');
	my $jfile = encode_json $u_data;

	my $write = {
		timestamp => &subs::rightNow(),
		app => &subs::unformat_name($app),
		notes => &subs::note_encrypter(&subs::suds_grabber(),$prompt),
		type => $upload_type,
		file => $jfile,
		uuid => $appt_uuid,
		duration => &subs::rightNow() - $start_timestamp,
	};
	$write->{'source'} = 'unclaimed' if $unclaimed;
	$write->{'warranty'} = &subs::rightNow() + (7 * 24 * 60 * 60 * 1000) if $unclaimed;
	&Manager::appointment_writer($c,$write);
	# Seal with the asking session's key, as a Camera capture does, so every house
	# machine can open what was made here. The worker's own fallback is for a
	# caller with no session (a script); it is not the house key on every node.
	&subs::file_encrypter({ app => &subs::unformat_name($app), suds => $data->{'suds'} });
	&Manager::centre_view_grabber({ c => $c, app => &subs::unformat_name($app), timestamp => &subs::rightNow(), cached => 'no' });

	return ('/file_open?appt_uuid=' . $appt_uuid . '&file_uuid=' . $file_uuid . '&app=' . $app,$u_data);
}

sub generate_ai_image {
	my ($data) = @_;
	$data->{'kind'} = 'image';
	return &generate_ai_media($data);
}

sub manager_file_maker {
	my $session_name = shift;
	my ($my_name,$hostname,$hostnamer,$database);
	(undef,$database) = &subs::database_grabber();
	$hostname = &subs::machine_hostname();
	$hostnamer = eval { return &subs::db_select('devices', ['name'], { hostname => $hostname } )->hash->{name} };
	$my_name = $session_name || &subs::setting_grabber({ app => 'me', setting => 'my_name' });
	# The computer segment is this machine's own name, never the mesh-synced
	# me/computer_name: a shared setting made two machines answer to one durable
	# id, so a device's stored homebase matched neither and nobody held its link.
	return &subs::machine_file_from(($my_name || $hostnamer || ''), $database, &subs::machine_name(), $hostname);

};

sub data_size {
	my $data = shift;
	my $data_size = $data;
	if ($data >= 1024000000) {
		$data_size = sprintf("%.2f", $data / 1000000000) . 'GB';
	}
	elsif ($data > 1024000) {
		$data_size = sprintf("%.2f", $data / 1000000) . 'MB';
	}

	elsif ($data > 1024) {
		$data_size = sprintf("%.2f", $data / 1000) . 'KB';
	}
	return $data_size;
}

sub usual_appointment_maker {
	my $data = shift;
	my $settings = shift;
	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $uuid = $data->{'uuid'};
	my $type = $data->{'type'};
	my $duration = $data->{'duration'};
	if ($settings->{'project'}) {
		$data->{'project'} = $settings->{'project'};
	}
	# More than one model can carry a default flag - a size and a drink, or a twin
	# left behind by a catalogue migration. Reading the database's row order made
	# two machines disagree about which rows a press starts: an unordered
	# `limit 1` follows whatever order each database happens to hold. A default
	# whose window contains this moment is the one wanted; when several do, the
	# oldest configured one wins, so the answer is the same on every machine and
	# a legacy second flag cannot displace the default the app already had.
	my $model_defaults = &subs::db_select('model', undef, { app => $app, def => 'on' })->hashes || [];
	my ($m) = sort {
		(0 + ($a->{'server_time'} || 0)) <=> (0 + ($b->{'server_time'} || 0))
		|| (0 + ($a->{'timestamp'} || 0)) <=> (0 + ($b->{'timestamp'} || 0))
		|| (($a->{'uuid'} // '') cmp ($b->{'uuid'} // ''))
	} grep { &default_attribute_time_checker($_, $timestamp) eq 'yes' } @{$model_defaults};
	$m ||= {};
	my ($model,$jmodel,$joptions);
	if ($m->{'uuid'}) {
		$model = {
			uuid => $m->{'uuid'},
			name => $m->{'name'},
			timestamp => $timestamp,
			quantity => ($data->{'quantity'} || $m->{'quantity'}),
			unit => $data->{'unit'} || $m->{'unit'},
			delay_start => $m->{'delay_start'},
			delay_stop => $m->{'delay_stop'}
		};
		$jmodel = encode_json $model;
	}

	if (($m->{'save_app'} || '') eq 'on' && $model->{'uuid'}) {
		$data->{'seen'} = 'yes';
		# A default the catalogue starts for the session is the session's step,
		# not the person's: the clothesline leaves it out however the session was
		# begun. The press's own source can be `manual` (a hand-started app), so
		# it must not ride into the child - only the selector routes name a
		# model or option the person picked, and they do not come through here.
		my %default_child = %{$data};
		delete $default_child{'source'};
		&source_appt_writer($m,\%default_child,'model');
	}

	my $def_options = &subs::db_select('option', undef, { app => $app, def => 'on' })->hashes;
	my $options = [];
	foreach my $do ( @{$def_options} ) {
		next unless &default_attribute_time_checker($do,$timestamp) eq 'yes';
		my $quantity = $do->{'quantity'};
		$quantity = ($data->{'quantity'} || $do->{'quantity'});
		push @{$options}, {
			uuid => $do->{'uuid'},
			timestamp => $timestamp,
			quantity => $quantity,
			unit => $do->{'unit'},
			name => $do->{'name'},
			delay_start => $do->{'delay_start'},
			delay_stop => $do->{'delay_stop'}
		};
		if ($do->{'save_app'} eq 'on') {
			$data->{'seen'} = 'yes';
			# the same rule as the default model above: a catalogue default is
			# the session's step, not the person's, whatever began the session
			my %default_child = %{$data};
			delete $default_child{'source'};
			&source_appt_writer($do,\%default_child,'option');
		}
	}
	if (scalar @{$options}) {
		$joptions = encode_json $options;
	}
	else { $options = undef; $joptions = undef; }

	return ($model,$options,$jmodel,$joptions);
}

# Restore the default model/option sessions beneath an appointment that came back
# from an undo snapshot or a records recovery. Those writers re-insert or update
# the row directly, so the children the live writer had started (and delete_app
# or the lost-session cleanup removed with it) are missing. The row is already in
# the table, so the maker writes each default closed over its recorded span or
# open from its recorded start, and source_appt_writer's same-app/source_uuid
# check leaves any child that is still there alone. The parent's details list
# takes the defaults only where the restored snapshot left them empty, so a hand-
# picked model or option survives the restore.
sub appointment_defaults_restore {
	my ($row, $settings) = @_;
	return 0 unless ref $row eq 'HASH';
	my $app = &subs::unformat_name($row->{'app'} // '');
	my $uuid = $row->{'uuid'} // '';
	my $type = lc($row->{'type'} // '');
	return 0 unless length $app && length $uuid;
	return 0 unless $type =~ /^(?:start|record|usual|stop)$/;
	$settings = &subs::settings_grabber({ app => $app }) unless ref $settings eq 'HASH';
	my %data = %{$row};
	$data{'app'} = $app;
	$data{'uuid'} = $uuid;
	my ($model, $options, $jmodel, $joptions) = &subs::usual_appointment_maker(\%data, $settings);
	$model ||= {};
	my %set;
	$set{'model'} = $jmodel if defined $jmodel && !(defined $row->{'model'} && length $row->{'model'});
	$set{'options'} = $joptions if defined $joptions && !(defined $row->{'options'} && length $row->{'options'});
	$set{'unit'} = $model->{'unit'} if defined $model->{'unit'} && length "$model->{'unit'}"
		&& !(defined $row->{'unit'} && length $row->{'unit'});
	$set{'quantity'} = $model->{'quantity'} if defined $model->{'quantity'} && length "$model->{'quantity'}"
		&& !(defined $row->{'quantity'} && length $row->{'quantity'});
	$set{'manufacturer'} = $model->{'manufacturer'} if defined $model->{'manufacturer'} && length "$model->{'manufacturer'}"
		&& !(defined $row->{'manufacturer'} && length $row->{'manufacturer'});
	if (keys %set) {
		&subs::db_update('appointments', \%set, { uuid => $uuid, app => $app });
		$row->{$_} = $set{$_} for keys %set;
	}
	return 1;
}

sub default_attribute_time_checker {
	my $d = shift;
	my $timestamp = shift;
	# A default's window is the person's clock, not the box's. The house keeps
	# its clock on UTC while the person reads Eastern, so an evening tea would
	# otherwise be read as a morning one and start at the wrong end of the day.
	# Adopt the house zone for the read and put the worker's own zone back; a
	# missing setting or a database that cannot answer leaves the process zone.
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) } || sub { };
	my @ts = localtime($timestamp / 1000);
	my $allowed_count = 0;

	my $def_month = eval { return decode_json $d->{'def_month'} } || [];
	my $allowed_month = scalar @{$def_month} == 0 ? 1 : 0;
	foreach my $dm ( @{$def_month} ) {
		if ($dm eq 'all') {
			$allowed_month = 1; last;
		} elsif ($dm eq 'none') {
			$allowed_month = 0; last;
		}
		else {
			my ($mon) = grep { $_->{'abbrev'} eq $dm } @{$gb::months};
			if ($mon->{'number'} == $ts[4]) {
				$allowed_month++;
			}
		}
	}
	if ($allowed_month > 0) {
		$allowed_count++;
	}

	my $def_day = eval { return decode_json $d->{'def_day'} } || [];
	my $allowed_day = scalar @{$def_day} == 0 ? 1 : 0;
	foreach my $dd ( @{$def_day} ) {
		if ($dd eq 'all') {
			$allowed_day = 1; last;
		} elsif ($dd eq 'none') {
			$allowed_day = 0; last;
		}	else {
			if ($dd == $ts[3]) {
				$allowed_day++;
			}
		}
	}
	if ($allowed_day > 0) {
		$allowed_count++;
	}

	my $def_wday = eval { return decode_json $d->{'def_wday'} } || [];
	my $allowed_wday = scalar @{$def_wday} == 0 ? 1 : 0;
	foreach my $dw ( @{$def_wday} ) {
		if ($dw eq 'all') {
			$allowed_wday = 1; last;
		} elsif ($dw eq 'none') {
			$allowed_wday = 0; last;
		} else {
			my ($wday) = grep { $_->{'abbrev'} eq $dw } @{$gb::wdays};
			if ($wday->{'number'} == $ts[6]) {
				$allowed_wday++;
			}
		}
	}
	if ($allowed_wday > 0) {
		$allowed_count++;
	}

	my $def_hour = eval { return decode_json $d->{'def_hour'} } || [];
	my $allowed_hour = scalar @{$def_hour} == 0 ? 1 : 0;
	foreach my $dh ( @{$def_hour} ) {
		if ($dh eq 'all') {
			$allowed_hour = 1; last;
		} elsif ($dh eq 'none') {
			$allowed_hour = 0; last;
		} else {
			my ($hour) = grep { $_->{'abbrev'} eq $dh } @{$gb::hours};
			if ($hour->{'number'} == $ts[2]) {
				$allowed_hour++;
			}
		}
	}
	if ($allowed_hour > 0) {
		$allowed_count++;
	}


	$restore_zone->();
	return $allowed_count == 4 ? 'yes' : 'no';
}

# The apps on the default-child write in flight, nearest last. A catalogue can
# name a cycle - app A's default model is B, and B's default is A - and every
# level used to mint a fresh uuid, so nothing bounded the tree. The chain holds
# the ancestry of the current write; a child whose app is already on it is left
# to the write above, which is already making it.
our @SOURCE_APPT_CHAIN;

sub source_appt_writer {
	my $m = shift;
	my $data = shift;
	my $table = shift;
	my $returner = {};
	my $app = $data->{'app'};
	# A top-level call (a press, or a correction from the details list) seeds
	# the chain with the app it is writing under. A nested call already has its
	# ancestry. local restores the chain when this call returns, even on die,
	# so a failed child cannot poison the next write.
	my @chain_before = @SOURCE_APPT_CHAIN;
	local @SOURCE_APPT_CHAIN = @chain_before
		? @chain_before
		: (($app // '') ne '' ? ($app) : ());
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $uuid = $data->{'uuid'};
	my $type = $data->{'type'};
	my $duration = $data->{'duration'};
	# The parent may have been stopped or deleted while this default's start was
	# still in flight - the model/option chain now runs after the press has its
	# header. A deleted parent writes nothing; a stopped one must not start a
	# child that nothing will ever stop.
	my $source_row = &subs::db_select('appointments', undef, { uuid => $uuid })->hashes->[0];
	return unless $source_row;
	if (($type eq 'start' || $type eq 'record')
		&& (($source_row->{'stop_seen'} || '') eq 'yes'
			|| ($source_row->{'type'} || '') =~ /^(?:stop|cancel)$/)) {
		return;
	}
	# An appointment that has already ended still takes a model or option when
	# the person corrects what happened: that child is a closed record over the
	# parent's own span, not a session starting now.
	my $closed = (($source_row->{'stop_seen'} || '') eq 'yes')
		|| ($source_row->{'type'} || '') =~ /^(?:stop|cancel)$/;
	my $char = eval { return decode_json $m->{'characteristics'} } || [];
	my $measures = { uuid => &subs::random_string_creator(19) };
	my $unit =  ($app eq $m->{'unit'}) ? $data->{'unit'} : $m->{'unit'};

	my $quantity = $data->{'quantity'} || $m->{'quantity'};

	# The app key is the unformatted name. appointment_writer unformats it on the
	# way in anyway; doing it here too makes the recursion check below find the
	# child it already made (a model named `Solitaire` and the `solitaire` app
	# are one row), so a resume does not write it a second time.
	my $child_app = &subs::unformat_name($m->{'name'});
	# A child the catalogue adds by default belongs to its parent; one the person
	# picked by hand from the appointment is their own step. Only the selector
	# routes name `manual`; every other caller - including a usual row already
	# carrying its own origin - writes a default.
	my $origin = (($data->{'source'} // '') eq 'manual') ? 'manual' : 'default';
	# A default that names an app already on this write's ancestry would start
	# itself again under a new uuid, forever. Leave it to the row that is already
	# in flight above; a sibling default on another branch is not on the chain
	# and still writes.
	return if grep { $_ eq $child_app } @SOURCE_APPT_CHAIN;
	my $recursion_check = &subs::db_select('appointments', undef, { app => $child_app, source_uuid => $uuid })->hashes;
	# Only a session child of the same kind holds the default in place. A purchase,
	# transfer leg or browser tab can share source_uuid and even the app name; it
	# is not the parent's model/option session and must not suppress this one.
	$recursion_check = [ grep { ($_->{'type'} // '') =~ /^(?:start|record|usual|stop|cancel|pause|add)$/ } @{$recursion_check || []} ];
	my $datas = {
		app => $child_app,
		timestamp => $timestamp,
		type => $type,
		duration => $duration || 1000,
		source_uuid => $uuid,
		# A default model or option is the parent's step, not the person's own:
		# the clothesline leaves it out however the parent was started. A manual
		# choice names itself so the clothesline can learn it like a press.
		source => $origin,
		unit => $data->{'unit'} || $m->{'unit'},
		quantity => ($data->{'quantity'} || $m->{'quantity'}),
		project => $data->{'project'} || $m->{'project'},
		manufacturer => $data->{'manufacturer'} || $m->{'manufacturer'},
		# The press that made this child has already drawn the window: a child
		# that forked its own centre view re-read and re-rendered the whole app
		# window on a 200-380 MB process, once per default model and option.
		# The writer drops the fork and its bookkeeping for a quiet child and
		# deletes the key before any insert (see Manager::appointment_writer).
		quiet_child => 1
	};

	if ($type eq 'start' && $m->{'delay_start'}) {
		my $t = &subs::time_abbrev_translator($m->{'delay_start'});
		$timestamp = $timestamp + $t;
		$datas->{'timestamp'} = $timestamp;
	}
	elsif ($type eq 'stop' && $data->{'delay_stop'}) {
		my $t = &subs::time_abbrev_translator($m->{'delay_stop'});
		$timestamp = $timestamp + $t;
		$datas->{'timestamp'} = $timestamp;
	}

	my $write_child = sub {
		my ($row) = @_;
		my $write_app = $row->{'app'} // '';
		# A characteristic can name a cycle just as a default can. Check the row
		# actually being written, then make its app the ancestry for anything it
		# starts below (the closed branch now starts the child's defaults too).
		return if grep { $_ eq $write_app } @SOURCE_APPT_CHAIN;
		local @SOURCE_APPT_CHAIN = (@SOURCE_APPT_CHAIN, $write_app);
		if (!$closed) {
			my $c = &subs::controller_builder();
			return &Manager::appointment_writer($c,$row);
		}
		# Write the child closed over the parent's span, the shape the stop path
		# leaves the model/option sessions it was already carrying in.
		my %done = %{$row};
		delete $done{'quiet_child'};
		my $cancelled = ($source_row->{'type'} || '') eq 'cancel';
		$done{'type'} = $cancelled ? 'cancel' : 'stop';
		if (!$cancelled && (($source_row->{'type'} || '') eq 'stop')) {
			# A stop parent names its span by the sign: a real stop has both ends,
			# while the usual keeps its press as either end. The child is written
			# over the same span in the stop shape, never with the parent's raw
			# timestamp and signed length (a positive usual would invert it).
			my $p_ts = 0 + ($source_row->{'timestamp'} // 0);
			my $p_dur = 0 + ($source_row->{'duration'} // 0);
			my ($p_start, $p_end);
			if (defined $source_row->{'stop_timestamp'} && length $source_row->{'stop_timestamp'}) {
				$p_start = $p_ts;
				$p_end = 0 + $source_row->{'stop_timestamp'};
			}
			elsif ($p_dur < 0) {
				$p_start = $p_ts;
				$p_end = $p_ts + abs($p_dur);
			}
			else {
				$p_end = $p_ts;
				$p_start = $p_ts - abs($p_dur);
			}
			$done{'timestamp'} = $p_start;
			$done{'duration'} = -abs($p_dur);
			$done{'stop_timestamp'} = $p_end;
			$done{'stop_seen'} = 'yes';
		}
		else {
			$done{'duration'} = defined $source_row->{'duration'} ? $source_row->{'duration'} : $done{'duration'};
			$done{'timestamp'} = $done{'timestamp'} || $source_row->{'timestamp'} || $timestamp;
			unless ($cancelled) {
				$done{'stop_seen'} = 'yes';
				$done{'stop_timestamp'} = (defined $source_row->{'stop_timestamp'} && length $source_row->{'stop_timestamp'})
					? $source_row->{'stop_timestamp'}
					: (($source_row->{'timestamp'} || $done{'timestamp'}) - ($source_row->{'duration'} || 0));
			}
		}
		$done{'seen'} = 'yes';
		$done{'server_time'} = &subs::rightNow();
		$done{'device'} = &subs::device_setter() unless $done{'device'};
		my $settings = &subs::settings_grabber({ app => $done{'app'} });
		$done{'pos'} = $settings->{'pos'} unless $done{'pos'};
		$done{'project'} = $settings->{'t_project'} unless $done{'project'};
		my $holder = $done{'timestamp'} > $done{'server_time'} ? $done{'timestamp'} : $done{'server_time'};
		$done{'warranty'} = $done{'warranty'}
			|| &Manager::warranty_resolve(($settings->{'warranty'} || '-10y'), $holder, 1)
			|| &subs::ago_calc(($settings->{'warranty'} || '-10y'), $holder);
		&subs::db_insert('appointments', \%done);
		# The child is closed, but it is still the app whose own defaults would
		# have started under it. Run the same maker the open path runs in
		# appointment_writer, now that the child row is in place: the defaults
		# read it as their source and are written closed over the same span, so
		# the correction carries the tree a live start leaves. The model and
		# options it returns belong on the child's own details list.
		my ($c_model, $c_options, $c_jmodel, $c_joptions) = &usual_appointment_maker(\%done, $settings);
		$c_model ||= {};
		my %maker;
		$maker{'model'} = $c_jmodel if defined $c_jmodel;
		$maker{'options'} = $c_joptions if defined $c_joptions;
		$maker{'unit'} = $c_model->{'unit'} if ($c_model->{'unit'} && !$done{'unit'});
		$maker{'quantity'} = $c_model->{'quantity'} if ($c_model->{'quantity'} && !$done{'quantity'});
		$maker{'server_time'} = &subs::rightNow() if keys %maker;
		&subs::db_update('appointments', \%maker, { uuid => $done{'uuid'}, app => $done{'app'} }) if keys %maker;
		# The past record moves the child app's budget the way a live session
		# does, and the header is drawn after the budget so its lights read the
		# new row.
		&Manager::budget_runner($done{'app'});
		&subs::source_header_printer([$done{'app'}], $done{'stop_timestamp'} || $done{'timestamp'});
		&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $done{'app'}, $done{'uuid'})});
		return \%done;
	};

	unless (scalar @{$recursion_check} > 0) {


		if ($table eq 'model') {

		}
		elsif ($table eq 'option') {

		}
		my $md5 = md5_sum $datas->{'source_uuid'} . '-' . $app . '-' . $timestamp . '-' . $datas->{'app'};
		$datas->{'uuid'} = $datas->{'source_uuid'} . '-' . $md5;# || &subs::random_string_creator(92);
		$returner = $write_child->($datas);
	}

	foreach my $ch ( @{$char} ) {
		if (($ch->{'save_appt'} || '') eq 'on') {
			$datas->{'app'} = &subs::unformat_name($ch->{'name'});
			$datas->{'source_uuid'} = $returner->{'uuid'};
			# A characteristic is still the child's own default, even when the
			# child itself was chosen by hand.
			$datas->{'source'} = 'default';
			$datas->{'quantity'} = $ch->{'value'};
			$datas->{'unit'} = $ch->{'unit'};
			my $md5 = md5_sum $datas->{'source_uuid'} . '-' . $app . '-' . $timestamp . '-' . $ch->{'name'};
			$datas->{'uuid'} = $datas->{'source_uuid'} . '-' . $md5,# || &subs::random_string_creator(92);
			$write_child->($datas);
		}
	}

}

# The running session a hand-started app belongs to. A catalogue name is shared
# by every app that offers it - programming is an option of laydown, office and
# garage_office - so the lookup cannot take the last match: an app that is not
# running would replace the parent that is. Only an open start/record at or
# before the press qualifies, and the last running match wins because the child
# row carries one source_uuid.
#
#   my $link = &subs::source_parent_link($app, $timestamp);
#   # { parent_uuid, table, catalog } or undef
sub source_parent_link {
	my ($app, $timestamp) = @_;
	return undef unless ($app // '') ne '';
	$timestamp ||= &subs::rightNow();
	my $link;
	foreach my $table ( qw/model option/ ) {
		my $catalog = &subs::db_select($table, undef, { name => $app })->hashes;
		foreach my $entry ( @{$catalog} ) {
			my $began = &subs::db_query('select uuid from appointments where app=? and (type=? or type=?) and stop_seen is null and timestamp <= ? order by timestamp desc limit 1',
				$entry->{'app'}, 'record', 'start', $timestamp)->hashes->[0];
			next unless $began && ($began->{'uuid'} // '') ne '';
			$link = { parent_uuid => $began->{'uuid'}, table => $table, catalog => $entry };
		}
	}
	return $link;
}

# The parent that names a session has already ended when its row is closed or
# gone. A resumed row that was an option or model of such a parent continues on
# its own: there is no running parent left for a later stop to close it, and the
# merge reconciliation must stop treating it as a child. A parent that is still
# running (or paused) keeps the link, so its own stop still closes the child.
sub source_parent_ended {
	my ($source_uuid) = @_;
	return 0 unless defined $source_uuid && length $source_uuid;
	my $parent = &subs::db_select('appointments', undef, { uuid => $source_uuid })->hashes->[0];
	return 1 unless $parent && ($parent->{'uuid'} // '') ne '';
	return 1 if (defined $parent->{'stop_seen'} && length $parent->{'stop_seen'});
	return (($parent->{'type'} // '') =~ /^(?:stop|cancel)$/) ? 1 : 0;
}

# A model/option session is a child appointment whose source_uuid names the
# parent session. The parent's own model/options list is what its details view
# reads, so the list follows the session: a start that attaches a child to a
# running parent adds the entry, and deleting the child leaves it. Only an entry
# that names the child's app is touched, so the other relationships that share
# source_uuid - a purchase to its transaction, the two legs of a transfer, a
# browser tab - are left alone.
sub source_model_option_add {
	my ($parent_uuid, $table, $entry) = @_;
	return unless ($parent_uuid // '') ne '' && ref $entry eq 'HASH';
	return unless $table eq 'model' || $table eq 'option';
	my $parent = &subs::db_select('appointments', undef, { uuid => $parent_uuid })->hashes->[0];
	return unless $parent && ($parent->{'uuid'} // '') ne '';
	if ($table eq 'model') {
		my $current = eval { return decode_json $parent->{'model'} } || {};
		return $parent if ($current->{'uuid'} // '') eq ($entry->{'uuid'} // '');
		&subs::db_update('appointments', { model => encode_json($entry) }, { uuid => $parent->{'uuid'}, app => $parent->{'app'} });
	}
	else {
		my $options = eval { return decode_json $parent->{'options'} } || [];
		return $parent if grep { ($_->{'uuid'} // '') eq ($entry->{'uuid'} // '') } @{$options};
		push @{$options}, $entry;
		&subs::db_update('appointments', { options => encode_json($options) }, { uuid => $parent->{'uuid'}, app => $parent->{'app'} });
	}
	&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $parent->{'app'}, $parent->{'uuid'})});
	return $parent;
}

sub source_model_option_remove {
	my ($parent_uuid, $child_app, $child_uuid, $child_type) = @_;
	return unless ($parent_uuid // '') ne '' && ($child_app // '') ne '';
	my $parent = &subs::db_select('appointments', undef, { uuid => $parent_uuid })->hashes->[0];
	return unless $parent && ($parent->{'uuid'} // '') ne '';
	# A child of another kind can share the parent's source_uuid and its app name
	# (a purchase whose item is also one of the transaction's models). Only a
	# session child, or one carrying the parent's own type, is a model/option.
	my $child_session = ($child_type // '') =~ /^(?:start|record|usual|add|stop|cancel)$/;
	return $parent unless $child_session || ($child_type // '') eq ($parent->{'type'} // '');
	# A second live child of the same app still holds the entry in the parent's list.
	my $live = &subs::db_query("select uuid from appointments where source_uuid = ? and app = ? and type not in ('stop','cancel') and uuid != ? limit 1",
		$parent_uuid, $child_app, ($child_uuid // ''))->hash;
	return $parent if $live && $live->{'uuid'};
	my $model = eval { return decode_json $parent->{'model'} } || {};
	my $options = eval { return decode_json $parent->{'options'} } || [];
	my $write = {};
	$write->{'model'} = undef if ($model->{'name'} // '') eq $child_app;
	my @kept = grep { ($_->{'name'} // '') ne $child_app } @{$options};
	$write->{'options'} = encode_json(\@kept) if scalar @kept != scalar @{$options};
	return $parent unless keys %{$write};
	&subs::db_update('appointments', $write, { uuid => $parent->{'uuid'}, app => $parent->{'app'} });
	&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $parent->{'app'}, $parent->{'uuid'})});
	return $parent;
}

# A parent session's model/option children are the sessions the default catalogue
# started under it (source_uuid names the parent). A stop closes those children
# on the machine that pressed it, but the stop travels the mesh as a row and the
# child is written on whichever machine started the app: either can arrive at a
# peer first, and a child that arrives after its parent's stop has nothing left
# to close it. Reconcile the pair whenever a row is merged, so a stopped parent
# never leaves a running default session behind on any machine. Only a running
# start/record is closed - a purchase, a transfer leg or a browser tab shares
# source_uuid but is not the parent's model/option session.
sub default_children_close {
	my ($parent) = @_;
	return [] unless ref $parent eq 'HASH';
	my $uuid = $parent->{'uuid'};
	return [] unless defined $uuid && length $uuid;
	my $closed = (defined $parent->{'stop_seen'} && length $parent->{'stop_seen'})
		|| (($parent->{'type'} // '') =~ /^(?:stop|cancel)$/);
	return [] unless $closed;
	my $cancelled = (($parent->{'type'} // '') eq 'cancel') ? 1 : 0;
	my $stop = (defined $parent->{'stop_timestamp'} && length $parent->{'stop_timestamp'})
		? $parent->{'stop_timestamp'}
		: ((defined $parent->{'timestamp'} && length $parent->{'timestamp'}) ? $parent->{'timestamp'} : &subs::rightNow());
	$stop = 0 + $stop;
	# The close belongs to the moment the parent's stop was written, not to the
	# moment this merge happens to run. Stamped at the stop, a peer's close can
	# never outrank a resume written after it, and the resume wins the merge on
	# every machine.
	my $parent_at = 0 + ($parent->{'server_time'} // 0);
	my $close_at = $parent_at > 0 ? $parent_at : &subs::rightNow();
	my @queue = ($uuid);
	my %seen = ($uuid => 1);
	my @closed;
	while (scalar @queue) {
		my $from = shift @queue;
		my $children = &subs::db_query("select uuid, app, timestamp, server_time from appointments where source_uuid = ? and (type = 'start' or type = 'record') and stop_seen is null order by cast(timestamp as integer)",
			$from)->hashes || [];
		foreach my $child ( @{$children} ) {
			my $child_uuid = $child->{'uuid'};
			next unless defined $child_uuid && length $child_uuid && !$seen{$child_uuid};
			$seen{$child_uuid} = 1;
			# A child written after the parent's stop is a resume, not a session the
			# stop left behind. Leave it - and its own children - running.
			next if $parent_at > 0 && (0 + ($child->{'server_time'} // 0)) > $parent_at;
			my $start = (defined $child->{'timestamp'} && $child->{'timestamp'} =~ /^\d+$/)
				? 0 + $child->{'timestamp'} : $stop;
			&subs::db_update('appointments', {
				type => ($cancelled ? 'cancel' : 'stop'),
				duration => $start - $stop,
				stop_timestamp => $stop,
				stop_seen => 'yes',
				seen => 'yes',
				server_time => $close_at,
			}, { uuid => $child_uuid, app => $child->{'app'} });
			push @closed, { app => $child->{'app'}, uuid => $child_uuid };
			push @queue, $child_uuid;
		}
	}
	return \@closed;
}

# A machine-local, append-only trace of what the sync decided. `manager.log`
# carries the errors and the panel log; this file answers "why did the laptop
# pull 120k rows again?" for a 72-hour watch, one JSON object per line.
#   2026-11-22T18:40:12-0500  {"event":"bands", ...}
# It is deliberately local (a `settings` or `cache` row would itself sync), it is
# written under flock because several workers pull at once, and it rotates at
# 20 MB keeping four parts. `sync_trace` never dies on a full disk: a missing
# trace must not stop a pull.
sub sync_trace {
	my ($event, $data) = @_;
	return unless defined $event && length $event;
	my $now = &subs::rightNow();
	my $record = { at => $now, iso => &subs::iso_local($now), host => &subs::machine_hostname(), event => $event };
	if (ref $data eq 'HASH') { $record->{$_} = $data->{$_} for keys %{$data}; }
	elsif (defined $data) { $record->{'value'} = $data; }
	my $line = eval { encode_json($record) };
	return unless defined $line && length $line;
	$line .= "\n";
	my $path = ($ENV{'HOME'} || '.') . '/sync.log';
	my $fh;
	return unless eval { sysopen($fh, $path, O_WRONLY | O_CREAT | O_APPEND, 0644) };
	return unless eval { flock($fh, LOCK_EX) };
	my $size = eval { -s $path } || 0;
	if ($size > 20 * 1024 * 1024) {
		close $fh;
		for my $i (reverse 1 .. 4) {
			eval { rename("$path.$i", $path . '.' . ($i + 1)) if -e "$path.$i" };
		}
		eval { rename($path, "$path.1") };
		return unless eval { sysopen($fh, $path, O_WRONLY | O_CREAT | O_APPEND, 0644) };
	}
	eval { syswrite($fh, $line) };
	eval { flock($fh, LOCK_UN) };
	close $fh;
	return 1;
}

# Re-entry guard for log_writer: see the note on the sub itself.
our $log_writer_busy;

sub log_writer {
	my $data = shift;
	# log_writer persists the log as a `settings` row, and writing that row
	# reads the terminal settings first. If that read has to write its own
	# uuid row (a fresh app with no uuid), and the write cannot see the
	# database, its own logging called back into here with no base case and
	# grew a forked test child to gigabytes (2026-12-25). A nested call
	# returns to its caller; the outer write is already making the entry.
	return $data if $log_writer_busy;
	local $log_writer_busy = 1;
	my $log_data;
	my $timestamp = &subs::rightNow();
	if ( eval { @{$data} } ) {
		$log_data = Dumper $data;
	}
	elsif ( eval { %{$data} } ) {
		$log_data = Dumper $data;
	}
	else {
		$log_data = $data;
	}
	my $settings = &subs::settings_grabber({ app => 'terminal' });

	$settings->{'log'} = eval { return decode_json $settings->{'log'} } || [];
	splice @{$settings->{'log'}}, 30;
	my $uuid = &subs::random_string_creator(10);
	my $logg = { timestamp => $timestamp, 'msg' => $log_data, uuid => $uuid };
	push @{$settings->{'log'}}, $logg;

	my $sl = encode_json $settings->{'log'};
	&subs::setting_setter({ app => 'terminal', setting => 'log', value => $sl });
	my $hostname = &subs::machine_hostname();
	&Websocket::send('server', { view => 'log', console => $logg, error => $uuid, whoami => ($ENV{'USER'} || ''), hostname => $hostname });
	return $data;
}

# Where an asset-only landing leaves its mark. The lander touches this after
# it fast-forwards the primary; a running worker sees a newer mtime and re-hashes
# the asset half of the revision. Server code stays frozen at boot because the
# process is still running the Perl it booted. Anonymous on purpose: the loaders
# that pin every named domain sub (t/91) have nothing to map here.
my $asset_revision_marker_path = sub {
	return $ENV{'JAWNOS_ASSET_REVISION_FILE'}
		if defined $ENV{'JAWNOS_ASSET_REVISION_FILE'} && length $ENV{'JAWNOS_ASSET_REVISION_FILE'};
	return ($ENV{'HOME'} || '.') . '/.president/asset-revision';
};

my $asset_revision_marker_mtime = sub {
	my $path = $asset_revision_marker_path->();
	my @st = stat($path);
	return $st[9] if defined $path && length $path && -e $path && $st[9];
	# A peer's checkout is updated by git, not by the lander's marker write:
	# without the marker the revision would never refresh and an open page
	# (the IDE window keeps its own styles) would never hear of the new
	# stylesheet. VERSION moves with every landing, so its mtime stands in
	# until the next marker write.
	my $root = $ENV{'JAWNOS_ASSET_REVISION_ROOT'};
	if (defined $root && length $root) {
		my @vst = stat("$root/VERSION");
		return $vst[9] if $vst[9];
	}
	my @vst = stat('VERSION');
	return $vst[9] || 0;
};

# The human version shown in the System view (and available to the peer
# handshake). Bumped per commit by scripts/version_bump.pl; stored in ./VERSION.
#
# An asset-only landing rewrites ./VERSION without restarting this process, and
# the lander touches the asset marker when it does. The cache has to follow that
# file: render_signature() keys cached HTML on the version, and the desktop
# supervisor reads /manager/health to decide whether the primary is stale. The
# marker is statted at most once a second, because jawn_version is hot.
sub jawn_version {
	my $now = int(time);
	if (!defined $jawn_version_marker_checked_at || $now != $jawn_version_marker_checked_at) {
		$jawn_version_marker_checked_at = $now;
		my $marker = $asset_revision_marker_mtime->();
		if ($marker && $marker > ($jawn_version_marker_seen_at // 0)) {
			$jawn_version_marker_seen_at = $marker;
			&jawn_version_forget();
		}
	}
	return $jawn_version_cache if $jawn_version_cache;
	my $v = eval { read_file('./VERSION') } || '';
	$v =~ s/\s+$//;
	$v = '0.0.0' unless $v =~ /\d/;
	return $jawn_version_cache = $v;
}

# A bump rewrites ./VERSION under a live process; whatever cached the old number
# (the Coding agent's commit subject reads it) must be told to forget it.
sub jawn_version_forget { undef $jawn_version_cache; }

# The tree's boot: the master writes ~/.president/pid once at boot, so its pid
# and mtime move only when the process does - and a quick restart can reuse a
# pid, which is why the stamp carries both. A browser compares it to tell a
# restart (which replaces the code and drops every media grant) from a socket
# that merely flapped, so the socket's connect and /manager/health must answer
# the same stamp: one helper, both callers.
sub jawn_boot_stamp {
	my $boot_file = &subs::home('~/.president/pid');
	return '' unless -e $boot_file;
	my $boot_pid = eval { read_file($boot_file) } // '';
	$boot_pid =~ s/\s+//g;
	return ((stat($boot_file))[9] || 0) . '-' . $boot_pid;
}

# The parts a live, no-restart landing can move. `server` is not one: only a
# restart can change the Perl this process runs. `widgets` and `chunks` are their
# own parts: an app chunk swaps under a live page instead of forcing the js reload.
my %ASSET_PART = ( js => 1, css => 1, views => 1, shell => 1, widgets => 1, chunks => 1 );

sub code_revision {
	my $marker = $asset_revision_marker_mtime->();
	return $code_revision_cache
		if $code_revision_cache && $marker <= ($code_revision_cache->{'asset_marker'} || 0);

	# A marker newer than the cache means an asset-only landing (JS/CSS/.ep) was
	# fast-forwarded into this tree. Re-read only those files; keep the frozen
	# server hash, commit and fingerprint this process booted with. The version
	# file did move, so forget its cache too.
	my $old = $code_revision_cache;
	my $refresh_assets = $old ? 1 : 0;
	&jawn_version_forget() if $refresh_assets;

	my @files;
	# The fingerprint is grouped as well as whole: a connected browser reads the
	# parts and asks what changed - a script (it must reload), a stylesheet (it
	# can point the link at the new build live), a template (re-render the open
	# windows), the shell or the server (reload / nothing) - before deciding how
	# to update itself. (See jawnosRevisionArrived in websocket.js.)
	my %part_canon = ( js => '', css => '', views => '', shell => '', widgets => '', chunks => '', server => '' );
	# Directories that are not the code this process runs. A worktree holds a
	# second copy of the tree, so an agent's edit there used to move the
	# revision a connected tab follows (a re-render, or a reload) and made
	# every fresh worker read tens of megabytes it never serves. Firmware
	# builds, staged releases and runtime state are the same kind of thing.
	my $not_running = qr{(?:^|/)(?:\.git|\.worktrees|node_modules|\.pio|build|releases|\.shots|jawnos-test-[^/]+)(?:/|$)};
	find({ no_chdir => 1, wanted => sub {
		my $n = $File::Find::name;
		return unless -f $n;
		return if $n =~ $not_running;
		push @files, $n if $n =~ /\.(pl|pm|ep|js|css)$/ || $n =~ m{(^|/)jawn$};
	} }, '.');
	@files = sort @files;
	my $canon = '';
	foreach my $f ( @files ) {
		my $part = 'server';
		# A widget is its own part, before the generic .js rule: it swaps in
		# place, so an edit must not read as a script change that reloads.
		$part = 'widgets' if $f =~ m{(^|/)public/js/widgets/};
		# A classic chunk swaps the same way; it is only "js" if it also slips
		# through the generic rule below.
		$part = 'chunks' if $f =~ m{(^|/)public/js/chunks/};
		$part = 'js' if $part ne 'widgets' && $part ne 'chunks' && $f =~ /\.js$/;
		$part = 'css' if $f =~ /\.css$/;
		$part = 'views' if $f =~ /\.ep$/;
		# the shell frames every page at once: it cannot be rebuilt under a live tab
		$part = 'shell' if $f =~ m{(^|/)manager\.html\.ep$} || $f =~ m{(^|/)templates/layouts/};
		# On an asset refresh the server code this process runs is still the boot
		# copy: do not read it again and do not let it move the part.
		next if $refresh_assets && !$ASSET_PART{$part};
		my $c = eval { read_file($f) };
		my $line = $f . ':' . md5_sum(defined $c ? $c : '') . "\n";
		$canon .= $line unless $refresh_assets;
		$part_canon{$part} .= $line;
	}
	my $parts = { map { $_ => md5_sum($part_canon{$_}) } sort keys %part_canon };
	$parts->{'server'} = $old->{'parts'}{'server'} if $refresh_assets;

	my ($commit,$branch,$dirty) = ('','',0);
	if (!$refresh_assets && -e '.git') {
		$commit = `git rev-parse HEAD 2>/dev/null`; chomp $commit;
		$branch = `git rev-parse --abbrev-ref HEAD 2>/dev/null`; chomp $branch;
		# untracked files are not what the app runs (and the auto-update watcher
		# ignores them too), so `dirty` means tracked files were modified
		$dirty = 1 if (`git status --porcelain --untracked-files=no 2>/dev/null` =~ /\S/);
	}
	my $hostname = $refresh_assets ? $old->{'hostname'} : &subs::machine_hostname();
	$code_revision_cache = {
		fingerprint => $refresh_assets ? $old->{'fingerprint'} : md5_sum($canon),
		commit => $refresh_assets ? $old->{'commit'} : $commit,
		branch => $refresh_assets ? $old->{'branch'} : $branch,
		dirty => $refresh_assets ? $old->{'dirty'} : $dirty,
		files => scalar @files,
		hostname => $hostname,
		signatorial => $refresh_assets ? $old->{'signatorial'} : &subs::signatorial_designer(),
		parts => $parts,
		asset_marker => $marker,
	};
	return $code_revision_cache;
}

# A money move is a warehouse row. Every transaction with an account is written
# to the warehouse as it is recorded - the same fields under the same names, so
# the budget can read the ledger without knowing it moved - and the row is keyed
# by the source transaction's uuid, so a re-write or a backfill cannot double it.
# kind='money' marks it; type and movement keep what the transaction was.
# (Lives here, not in Manager.pl, so the boot process can run backfills.)
sub warehouse_money_mirror {
	my $row = shift;
	return unless $row && $row->{'uuid'};
	my $type = $row->{'type'} || '';
	# Only the transaction is a money move. A purchase row is the item and vendor
	# breakdown of that transaction and carries the same account and total, so
	# mirroring it as well counted one payment two or three times (a payment with
	# a vendor row and an item row wrote three). Transfers are type 'transaction'
	# too, so both legs still mirror. The old purchases' ledger rows are removed by
	# the money_ledger_transaction_rows backfill.
	return unless $type eq 'transaction';
	return unless $row->{'account'} && $row->{'account'} ne '';
	# an inventory row is a balance anchor, not a move; it already has its own
	# warehouse row (kind inventory)
	return if ($row->{'movement'} || '') eq 'inventory';
	my $exists = &subs::db_query('select uuid, app from warehouse where kind=? and uuid=? limit 1', 'money', $row->{'uuid'})->hashes->[0];
	if ($exists) {
		# The appointment can be corrected after it was first mirrored (its app
		# renamed, a bad label repaired). The ledger row is keyed by that uuid, so
		# refresh the label rather than leaving the first write's value behind.
		my $app = defined $row->{'app'} ? "$row->{'app'}" : '';
		&subs::db_update('warehouse', { app => $app }, { kind => 'money', uuid => $row->{'uuid'} })
			if $app ne '' && $app !~ /^\s*\{/ && $app ne ($exists->{'app'} // '');
		return;
	}
	my $movement = $row->{'movement'};
	$movement = 'expense' if (!defined $movement || $movement eq '') && $type eq 'purchase';
	# A refund is kept on its appointment with the positive figures the form
	# showed, but the ledger has to carry the direction of the money: a refund of
	# an expense (in) puts money back, a refund of an income (out) takes it back
	# out, so only the 'out' row is negated.
	my %money = map { $_ => $row->{$_} } qw/amount tax aux total/;
	if (($movement // '') eq 'refund' && ($row->{'refund_direction'} // '') eq 'out') {
		foreach my $f ( keys %money ) {
			$money{$f} = $money{$f} * -1 if defined $money{$f} && $money{$f} ne '';
		}
	}
	&subs::db_insert('warehouse', {
		kind => 'money',
		type => $type,
		movement => $movement,
		app => $row->{'app'},
		account => $row->{'account'},
		project => $row->{'project'},
		item => $row->{'item'},
		model => $row->{'model'},
		quantity => $row->{'quantity'},
		unit => $row->{'unit'},
		amount => $money{'amount'},
		tax => $money{'tax'},
		aux => $money{'aux'},
		total => $money{'total'},
		duration => $row->{'duration'},
		vendor => $row->{'vendor'},
		manufacturer => $row->{'manufacturer'},
		currency => $row->{'currency'},
		notes => $row->{'notes'},
		state => $row->{'state'},
		warranty => $row->{'warranty'},
		place => $row->{'place'},
		data => $row->{'data'},
		uuid => $row->{'uuid'},
		app_uuid => $row->{'uuid'},
		source_uuid => $row->{'source_uuid'},
		timestamp => $row->{'timestamp'},
		server_time => &subs::rightNow(),
	});
}

sub accounting_account_ensure {
	my ($code,$name,$type,$normal,$app) = @_;
	my $row = &db_query('select code from ledger_accounts where code=?', $code)->hashes->[0];
	return $code if $row;
	&db_insert('ledger_accounts', {
		code => $code, name => $name, type => $type, normal => $normal,
		app => ($app // ''), active => 'yes', server_time => &rightNow()
	});
	return $code;
}

sub accounting_bank_account {
	my $account = shift || '';
	return $accounting_account_cache{"asset\0$account"} if defined $accounting_account_cache{"asset\0$account"};
	# a payable is a liability, not a place money sits
	if ($account eq 'accounts_payable') {
		return $accounting_account_cache{"asset\0$account"} = &accounting_account_ensure(2000, 'Accounts Payable', 'liability', 'credit', '');
	}
	my $row = &db_query("select code from ledger_accounts where app=? and type='asset' and cast(code as integer) between 1000 and 1099 limit 1", $account)->hashes->[0];
	return $accounting_account_cache{"asset\0$account"} = $row->{'code'} if $row;
	my $max = (&db_query("select coalesce(max(cast(code as integer)),999) as m from ledger_accounts where type='asset' and cast(code as integer) between 1000 and 1099")->hashes->[0]->{'m'} || 0) + 0;
	my $code = $max >= 1000 ? $max + 10 : 1000;
	$code = 1090 if $code > 1090;
	return $accounting_account_cache{"asset\0$account"} = &accounting_account_ensure($code, &format_name($account), 'asset', 'debit', $account);
}

sub accounting_app_account {
	my ($app,$type) = @_;
	$app = 'unknown' unless defined $app && length $app;
	$type = ($type || '') eq 'income' ? 'income' : 'expense';
	return $accounting_account_cache{"$type\0$app"} if defined $accounting_account_cache{"$type\0$app"};
	my $row = &db_query('select code from ledger_accounts where app=? and type=? limit 1', $app, $type)->hashes->[0];
	return $accounting_account_cache{"$type\0$app"} = $row->{'code'} if $row;
	my $base = $type eq 'income' ? 4000 : 5000;
	my $max = (&db_query('select coalesce(max(cast(code as integer)),?) as m from ledger_accounts where type=? and cast(code as integer) between ? and ?', $base - 1, $type, $base, $base + 999)->hashes->[0]->{'m'} || 0) + 0;
	my $code = $max + 1;
	return $accounting_account_cache{"$type\0$app"} = &accounting_account_ensure($code, &format_name($app), $type, ($type eq 'income' ? 'credit' : 'debit'), $app);
}

sub accounting_journal_add {
	my ($entry,$timestamp,$lines,$meta) = @_;
	my $n = 0;
	foreach my $line ( @{$lines} ) {
		my ($code,$debit,$credit) = @{$line};
		$debit = defined $debit ? $debit + 0 : 0;
		$credit = defined $credit ? $credit + 0 : 0;
		next if abs($debit) < 0.0001 && abs($credit) < 0.0001;
		$n++;
		&db_insert('journal', {
			uuid => $entry . '-' . $n,
			entry_uuid => $entry,
			timestamp => $timestamp,
			account_code => $code,
			debit => sprintf('%.4f', $debit),
			credit => sprintf('%.4f', $credit),
			currency => ($meta->{'currency'} // ''),
			memo => substr(($meta->{'memo'} // ''), 0, 490),
			source_uuid => ($meta->{'source_uuid'} // ''),
			source_kind => ($meta->{'source_kind'} // ''),
			app => ($meta->{'app'} // ''),
			account => ($meta->{'account'} // ''),
			server_time => &rightNow()
		});
	}
	return $n;
}

1;
